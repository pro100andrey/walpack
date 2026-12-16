@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/src/format/constants.dart';
import 'package:walpack/src/format/safe_uint64.dart';
import 'package:walpack/src/format/superblock.dart';
import 'package:walpack/src/format/toc.dart';
import 'package:walpack/src/format/wal_frame.dart';
import 'package:walpack/src/io/file_lock_strategy.dart'
    show canonicalizePath, isLockContentionError;
import 'package:walpack/src/io/posix_fs.dart';
import 'package:walpack/src/testing/shared_memory.dart';
import 'package:walpack/walpack.dart';
import 'package:walpack/walpack_io.dart';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

Uint8List _blob(int length, int seed) => Uint8List.fromList(
  List<int>.generate(length, (i) => (i * seed + 13) & 0xFF),
);

void main() {
  group('Fix #1 — Buffer reuse / mutation protection', () {
    test(
      'reusing small <= 4 KiB buffer across puts in one commit works',
      () async {
        final backend = MemoryStorageBackend();
        final pack = await WalPack.open(backend: backend);
        final buf = Uint8List.fromList(List<int>.filled(1024, 0x11));

        final res = await pack.commit((tx) {
          tx.putChunk('a', buf, codecId: codecIdNone);
          buf.fillRange(0, buf.length, 0x22);
          tx.putChunk('b', buf, codecId: codecIdNone);
          buf.fillRange(0, buf.length, 0x33);
          tx.appendOp(opType: 1, payload: buf);
          buf.fillRange(0, buf.length, 0x44);
          tx.appendOp(opType: 2, payload: buf);
        });
        expect(res, isA<CommitCommitted>());
        expect(
          await pack.readChunk('a'),
          equals(Uint8List(1024)..fillRange(0, 1024, 0x11)),
        );
        expect(
          await pack.readChunk('b'),
          equals(Uint8List(1024)..fillRange(0, 1024, 0x22)),
        );
        final ops = await pack.readOps();
        expect(ops, hasLength(2));
        expect(
          ops[0].payload,
          equals(Uint8List(1024)..fillRange(0, 1024, 0x33)),
        );
        expect(
          ops[1].payload,
          equals(Uint8List(1024)..fillRange(0, 1024, 0x44)),
        );
        await pack.close();

        final reopened = await WalPack.inMemory(
          initialBytes: backend.toBytes(),
        );
        expect(reopened.lastSeq, 1);
        expect(
          await reopened.readChunk('a'),
          equals(Uint8List(1024)..fillRange(0, 1024, 0x11)),
        );
        expect((await reopened.verifyIntegrity()).isValid, isTrue);
        await reopened.close();
      },
    );

    test(
      'mutating large > 4 KiB borrowed buffer in commit throws StateError '
      'before write',
      () async {
        final backend = MemoryStorageBackend();
        final pack = await WalPack.open(backend: backend);
        final beforeLen = await backend.length();
        final buf = _blob(8192, 5);

        await expectLater(
          pack.commit((tx) {
            tx.putChunk('a', buf, codecId: codecIdNone);
            buf[100] ^= 0xFF;
            tx.putChunk('b', _blob(8192, 9), codecId: codecIdNone);
          }),
          throwsStateError,
        );
        expect(pack.lastSeq, 0);
        expect(await backend.length(), beforeLen);
        expect(pack.containsChunk('a'), isFalse);

        // Same protection for large uncompressed ops.
        final opBuf = _blob(8192, 7);
        await expectLater(
          pack.commit((tx) {
            tx.appendOp(opType: 1, payload: opBuf);
            opBuf[42] ^= 0xFF;
          }),
          throwsStateError,
        );
        expect(pack.lastSeq, 0);
        expect(await backend.length(), beforeLen);
        await pack.close();
      },
    );
  });

  group('Fix #2 — Pre-write and pre-swap limit enforcement', () {
    test('commit enforces maxEntryCount before writing', () async {
      final backend = MemoryStorageBackend();
      const options = WalPackOptions(
        limits: WalPackLimits(maxEntryCount: 10),
      );
      final pack = await WalPack.open(backend: backend, options: options);
      for (var i = 0; i < 10; i++) {
        await pack.putChunk('k$i', _utf8('v$i'));
      }
      final beforeLen = await backend.length();
      await expectLater(
        pack.putChunk('k10', _utf8('overflow')),
        throwsArgumentError,
      );
      expect(pack.chunkCount, 10);
      expect(await backend.length(), beforeLen);

      // Overwriting an existing key or delete+add stays within maxEntryCount.
      await pack.putChunk('k0', _utf8('updated'));
      await pack.commit((tx) {
        tx
          ..deleteChunk('k1')
          ..putChunk('k10', _utf8('ok'));
      });
      expect(pack.chunkCount, 10);
      await pack.compact();
      await pack.close();

      final reopened = await WalPack.inMemory(
        initialBytes: backend.toBytes(),
        options: options,
      );
      expect(reopened.chunkCount, 10);
      await reopened.close();
    });

    test(
      'compact checks maxEntryCount, maxTocBytes, maxBaseIndexBytes '
      'before swap',
      () async {
        // 1. maxEntryCount via rewrite
        final b1 = MemoryStorageBackend();
        const limEntries = WalPackOptions(
          limits: WalPackLimits(maxEntryCount: 3),
        );
        final p1 = await WalPack.open(backend: b1, options: limEntries);
        await p1.putChunk('a', _utf8('1'));
        await p1.putChunk('b', _utf8('2'));
        final snap1 = b1.toBytes();
        await expectLater(
          p1.compact(
            rewrite: (rb) {
              rb
                ..putChunk('c', _utf8('3'))
                ..putChunk('d', _utf8('4'));
            },
          ),
          throwsStateError,
        );
        expect(p1.generation, 1);
        expect(b1.toBytes(), equals(snap1));
        await p1.close();

        // 2. maxTocBytes
        final b2 = MemoryStorageBackend();
        const limToc = WalPackOptions(
          limits: WalPackLimits(maxTocBytes: 40),
        );
        final p2 = await WalPack.open(backend: b2, options: limToc);
        await p2.putChunk('long-key-to-exceed-tiny-toc', _utf8('v'));
        final snap2 = b2.toBytes();
        await expectLater(p2.compact, throwsStateError);
        expect(p2.generation, 1);
        expect(b2.toBytes(), equals(snap2));
        await p2.close();

        // 3. maxBaseIndexBytes
        final b3 = MemoryStorageBackend();
        const limIdx = WalPackOptions(
          limits: WalPackLimits(maxBaseIndexBytes: 10),
        );
        final p3 = await WalPack.open(backend: b3, options: limIdx);
        await p3.putChunk(
          'k',
          _utf8('v'),
          stringIndexes: const {'tag': 'long-index-value-exceeds-10-bytes'},
        );
        final snap3 = b3.toBytes();
        await expectLater(p3.compact, throwsStateError);
        expect(p3.generation, 1);
        expect(b3.toBytes(), equals(snap3));
        await p3.close();
      },
    );
  });

  group('Fix #3 — Reject unpaired UTF-16 surrogates', () {
    test(
      'rejects unpaired surrogates in keys, deletes, index names and values',
      () async {
        final pack = await WalPack.inMemory();
        const badStrings = ['a\uD800', '\uDC00b', 'x\uD800y', '\uD800\uD800'];

        for (final bad in badStrings) {
          await expectLater(
            pack.putChunk(bad, _utf8('v')),
            throwsArgumentError,
          );
          await expectLater(pack.deleteChunk(bad), throwsArgumentError);
          await expectLater(
            pack.putChunk('ok', _utf8('v'), intIndexes: {bad: 1}),
            throwsArgumentError,
          );
          await expectLater(
            pack.putChunk('ok', _utf8('v'), stringIndexes: {bad: 'v'}),
            throwsArgumentError,
          );
          await expectLater(
            pack.putChunk('ok', _utf8('v'), stringIndexes: {'tag': bad}),
            throwsArgumentError,
          );
        }

        // Valid surrogate pairs (emoji) succeed and survive compaction.
        await pack.putChunk(
          'page/🎨',
          _utf8('art'),
          stringIndexes: const {'emoji/🔥': '🚀✨'},
        );
        await pack.compact();
        expect(await pack.readChunk('page/🎨'), equals(_utf8('art')));
        expect(
          pack.queryStringIndex('emoji/🔥', prefix: '🚀'),
          equals(['page/🎨']),
        );
        await pack.close();
      },
    );
  });

  group('Fix #4 — Post-swap failure & two-phase lock generation', () {
    test(
      'failAfterAtomicSwap reloads state so NoLockStrategy commits stay valid',
      () async {
        final mem = MemoryStorageBackend();
        final faulty = FaultInjectionBackend(mem);
        final pack = await WalPack.open(backend: faulty);
        for (var i = 0; i < 5; i++) {
          await pack.putChunk('k$i', _blob(512, i + 1), codecId: codecIdNone);
        }

        faulty.failAfterAtomicSwap = true;
        await expectLater(pack.compact, throwsA(isA<InjectedFaultException>()));

        // Handle reloaded the swapped generation instead of keeping stale
        // offsets.
        expect(pack.generation, 2);
        await pack.putChunk('after_swap_err', _utf8('still-valid'));
        expect((await pack.verifyIntegrity()).isValid, isTrue);
        await pack.close();

        final reopened = await WalPack.inMemory(initialBytes: mem.toBytes());
        expect(reopened.generation, 2);
        expect(
          await reopened.readChunk('after_swap_err'),
          equals(_utf8('still-valid')),
        );
        expect((await reopened.verifyIntegrity()).isValid, isTrue);
        await reopened.close();
      },
    );

    test(
      'failAfterAtomicSwap during auto-compaction reloads cleanly',
      () async {
        final mem = MemoryStorageBackend();
        final faulty = FaultInjectionBackend(mem);
        final pack = await WalPack.open(
          backend: faulty,
          options: const WalPackOptions(
            compactionPolicy: CompactionPolicy.auto(maxWalFrames: 2),
          ),
        );
        await pack.putChunk('k1', _utf8('v1'));
        faulty.failAfterAtomicSwap = true;
        final res = await pack.putChunk('k2', _utf8('v2'));
        expect(res, isA<CommitCommitted>());
        expect(
          (res as CommitCommitted).autoCompactionError,
          isA<InjectedFaultException>(),
        );
        expect(pack.generation, 2);

        // Next commit writes at the new generation's valid WAL offset.
        await pack.putChunk('k3', _utf8('v3'));
        expect((await pack.verifyIntegrity()).isValid, isTrue);
        await pack.close();
      },
    );

    test('poisons handle when both post-swap and reload fail', () async {
      final mem = MemoryStorageBackend();
      final faulty = _FailSwapAndReopenBackend(mem);
      final pack = await WalPack.open(backend: faulty);
      await pack.putChunk('k1', _utf8('v1'));

      faulty.arm = true;
      await expectLater(pack.compact, throwsA(isA<InjectedFaultException>()));

      // Handle is poisoned: subsequent reads/writes fail with StateError.
      expect(() => pack.chunkCount, throwsStateError);
      await expectLater(pack.putChunk('k2', _utf8('v2')), throwsStateError);
      await pack.close();
    });

    test(
      'two-phase lock generation handles crash before and after rename '
      'without ABA bug',
      () async {
        final tempDir = Directory.systemTemp.createTempSync('wpk_2phase_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final path = '${tempDir.path}/c.wpk';

        final writer = await WalPack.openFile(path);
        final peer = await WalPack.openFile(path);
        await writer.putChunk('k1', _utf8('v1'));
        await peer.sync();
        expect(peer.generation, 1);

        // Case A: Crash after writing [1, 2, cid, 0] to .lock before rename.
        final lockStrategy = AdjacentLockStrategy(path);
        await lockStrategy.withExclusiveLock(() async {
          lockStrategy.writeSnapshotStateSync(
            committed: 1,
            pending: 2,
            containerId: writer.containerId,
            snapshotId: WalPackId.zero,
          );
        });
        // Peer must reopen & inspect superblock (sees disk gen 1).
        expect(await peer.sync(), isA<SyncUpToDate>());
        // Next writer commit heals .lock back to [1, 1, cid, sid].
        await writer.putChunk('k2', _utf8('v2'));
        await lockStrategy.withSharedLock(() async {
          expect(
            lockStrategy.readSnapshotStateSync(),
            equals((
              committed: 1,
              pending: 1,
              containerId: writer.containerId,
              snapshotId: writer.snapshotId,
            )),
          );
        });

        // Case B: Crash after rename (disk gen 2) while .lock still has [1, 2].
        await writer.compact();
        expect(writer.generation, 2);
        await lockStrategy.withExclusiveLock(() async {
          lockStrategy.writeSnapshotStateSync(
            committed: 1,
            pending: 2,
            containerId: writer.containerId,
            snapshotId: WalPackId.zero,
          );
        });
        // Peer sees committed=1 != pending=2 -> reopens, observes disk gen 2!
        final syncRes = await peer.sync();
        expect(syncRes, isA<SyncCompacted>());
        expect(peer.generation, 2);
        expect(await peer.readChunk('k2'), equals(_utf8('v2')));

        // Peer commit heals .lock to [2, 2, cid, sid] without writing to
        // unlinked inode.
        await peer.putChunk('k3', _utf8('v3'));
        await lockStrategy.withSharedLock(() async {
          expect(
            lockStrategy.readSnapshotStateSync(),
            equals((
              committed: 2,
              pending: 2,
              containerId: writer.containerId,
              snapshotId: writer.snapshotId,
            )),
          );
        });
        await writer.sync();
        expect(await writer.readChunk('k3'), equals(_utf8('v3')));

        await lockStrategy.close();
        await peer.close();
        await writer.close();
      },
    );
  });

  group('Fix #5 — webSafeIntegers portability option', () {
    test(
      'webSafeIntegers: true rejects > 2^53 - 1 and < -(2^53 - 1)',
      () async {
        final strict = await WalPack.inMemory(
          options: const WalPackOptions(webSafeIntegers: true),
        );
        await strict.putChunk(
          'edge',
          _utf8('ok'),
          intIndexes: const {
            'max': maxJsSafeInteger,
            'min': minJsSafeInteger,
          },
        );
        await expectLater(
          strict.putChunk(
            'over',
            _utf8('bad'),
            intIndexes: const {'v': maxJsSafeInteger + 1},
          ),
          throwsArgumentError,
        );
        await expectLater(
          strict.putChunk(
            'under',
            _utf8('bad'),
            intIndexes: const {'v': minJsSafeInteger - 1},
          ),
          throwsArgumentError,
        );
        await strict.close();

        // Default (false) allows full 64-bit signed ints on VM.
        final native = await WalPack.inMemory();
        await native.putChunk(
          'big64',
          _utf8('ok'),
          intIndexes: const {'v': 1 << 60},
        );
        await native.compact();
        expect(native.queryIntIndex('v', min: 1 << 59), equals(['big64']));
        await native.close();
      },
    );
  });

  group(
    'Fix #6 — watch() emits peer changes even after local sync/commit/compact',
    () {
      test(
        'forwards external SyncAppended and SyncCompacted discovered during '
        'commit/sync',
        () async {
          final shared = SharedMemoryStorage();
          final p1 = await WalPack.open(
            backend: shared.openBackend(),
            options: WalPackOptions(lockStrategy: shared.openLock()),
          );
          final p2 = await WalPack.open(
            backend: shared.openBackend(),
            options: WalPackOptions(lockStrategy: shared.openLock()),
          );

          final events = <SyncResult>[];
          final sub = p2
              .watch(interval: const Duration(seconds: 60))
              .listen(events.add);

          // Peer p1 commits, then p2 commits (internally calls _syncLocked).
          await p1.putChunk('from_p1', _utf8('1'));
          await p2.putChunk('from_p2', _utf8('2'));
          await Future<void>.delayed(const Duration(milliseconds: 10));

          expect(events, hasLength(1));
          expect(events.single, isA<SyncAppended>());

          // Peer p1 compacts, then p2 calls explicit sync().
          await p1.compact();
          await p2.sync();
          await Future<void>.delayed(const Duration(milliseconds: 10));

          expect(events, hasLength(2));
          expect(events[1], isA<SyncCompacted>());

          await sub.cancel();
          await p1.close();
          await p2.close();
        },
      );
    },
  );

  group('Fix #7 — Explicit flush() and CommitNoOp flush', () {
    test(
      'flush() and CommitNoOp(flush: true) persist buffered '
      'flushOnCommit: false writes',
      () async {
        final mem = MemoryStorageBackend(trackDurability: true);
        final pack = await WalPack.open(
          backend: mem,
          options: const WalPackOptions(flushOnCommit: false),
        );
        await pack.putChunk('a', _utf8('1'));
        await pack.flush();
        await pack.putChunk('b', _utf8('2'));
        mem.simulateCrash();

        final reopened1 = await WalPack.open(backend: mem);
        expect(reopened1.containsChunk('a'), isTrue);
        expect(reopened1.containsChunk('b'), isFalse);
        await reopened1.close();

        // Now test CommitNoOp with flush: true flushing prior unflushed commit.
        final mem2 = MemoryStorageBackend(trackDurability: true);
        final pack2 = await WalPack.open(
          backend: mem2,
          options: const WalPackOptions(flushOnCommit: false),
        );
        await pack2.putChunk('x', _utf8('persisted-via-noop'));
        final noOp = await pack2.commit((_) {}, flush: true);
        expect(noOp, isA<CommitNoOp>());
        mem2.simulateCrash();

        final reopened2 = await WalPack.open(backend: mem2);
        expect(reopened2.containsChunk('x'), isTrue);
        await reopened2.close();
      },
    );
  });

  group('Fix #8 — Mode-restricted temp files on POSIX', () {
    test(
      'backupToFile preserves 0600 permissions including into new nested dir',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_perm_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final src = '${dir.path}/secret.wpk';
        final dst = '${dir.path}/nested/backup.wpk';

        final pack = await WalPack.openFile(src);
        await pack.putChunk('k', _utf8('secret-data'));
        PosixFs.chmod(src, 384); // 0600

        await pack.backupToFile(dst);
        expect(File(dst).statSync().mode & 0x1FF, 384);

        await pack.compact();
        expect(File(src).statSync().mode & 0x1FF, 384);
        await pack.close();
      },
      testOn: 'linux || mac-os',
    );
  });

  group('Fix #9 — Lock error classification', () {
    test(
      'isLockContentionError distinguishes contention from permanent OS errors',
      () {
        bool contention(int code) => isLockContentionError(
          FileSystemException('lock', '', OSError('', code)),
        );

        if (Platform.isWindows) {
          // ERROR_SHARING_VIOLATION (32) / ERROR_LOCK_VIOLATION (33).
          expect(contention(32), isTrue);
          expect(contention(33), isTrue);
          // ERROR_ACCESS_DENIED (5) / ERROR_INVALID_HANDLE (6).
          expect(contention(5), isFalse);
          expect(contention(6), isFalse);
        } else {
          final isDarwin = Platform.isMacOS || Platform.isIOS;
          // EAGAIN (11 on Linux, 35 on Darwin) / EACCES (13).
          expect(contention(isDarwin ? 35 : 11), isTrue);
          expect(contention(13), isTrue);
          // EBADF (9) / ENOLCK (37 on Linux, 77 on Darwin).
          expect(contention(9), isFalse);
          expect(contention(isDarwin ? 77 : 37), isFalse);
        }
        expect(
          isLockContentionError(const FileSystemException('no os error')),
          isFalse,
        );
      },
    );
  });

  group(
    'Fix #10 — Torn tail non-accumulation and truncation on smaller commit',
    () {
      test(
        'repeated sync() does not accumulate recoveredTornBytes; smaller '
        'commit truncates tail',
        () async {
          final shared = SharedMemoryStorage();
          final writer = await WalPack.open(
            backend: shared.openBackend(),
            options: WalPackOptions(lockStrategy: shared.openLock()),
          );
          final reader = await WalPack.open(
            backend: shared.openBackend(),
            options: WalPackOptions(
              readOnly: true,
              lockStrategy: shared.openLock(),
            ),
          );

          await writer.putChunk('a', _utf8('hello'));
          await reader.sync();

          // Inject 120 bytes of torn tail at EOF (simulating crashed writer).
          final torn = Uint8List.fromList(List<int>.filled(120, 0xAB));
          final baseLen = await writer.backend.length();
          await writer.backend.writeSegmentsAt(baseLen, [torn]);

          // Repeated syncs on reader must report 120, NOT 240/360.
          await reader.sync();
          expect(reader.stats.recoveredTornBytes, 120);
          await reader.sync();
          await reader.sync();
          expect(reader.stats.recoveredTornBytes, 120);

          // Writable handle syncs 120B torn tail, then writes smaller frame.
          await writer.sync();
          expect(writer.stats.recoveredTornBytes, 120);
          final res = await writer.appendOp(opType: 1, payload: _utf8('hi'));
          expect((res as CommitCommitted).frameBytes, lessThan(120));
          expect(writer.stats.recoveredTornBytes, 120);
          expect((await writer.verifyIntegrity()).isValid, isTrue);

          await reader.close();
          await writer.close();
        },
      );
    },
  );

  group('Fix #11 & WLPK v2 format hardening', () {
    test(
      'detects metadata corruption and op payload corruption in > 64 KiB frame',
      () async {
        final backend = MemoryStorageBackend();
        final pack = await WalPack.open(backend: backend);
        final bigChunk = _blob(80 * 1024, 3);
        final bigOp = _blob(16 * 1024, 11);
        await pack.commit((tx) {
          tx
            ..putChunk('big', bigChunk, codecId: codecIdNone)
            ..appendOp(opType: 7, payload: bigOp);
        });
        // Add a second frame so the >64 KiB frame is NOT the last frame.
        await pack.putChunk('tail', _utf8('end'));
        final frames = await pack.readWalFrames();
        final frame = frames.first;
        final cleanBytes = backend.toBytes();
        await pack.close();

        // 1. Corrupt a byte inside metadata -> caught on open via metaCrc32.
        final badMeta = Uint8List.fromList(cleanBytes);
        badMeta[frame.fileOffset + frameHeaderSize + frameMetaPrefixSize + 2] ^=
            0x01;
        await expectLater(
          WalPack.inMemory(initialBytes: badMeta),
          throwsA(isA<WalPackCorruptException>()),
        );

        // 2. Corrupt a byte in op payload -> caught on readOps/verifyIntegrity.
        final badOp = Uint8List.fromList(cleanBytes);
        final opOffset = frame.ops.single.fileOffset;
        badOp[opOffset + 5] ^= 0x01;
        final reopened = await WalPack.inMemory(initialBytes: badOp);
        await expectLater(
          reopened.readOps(),
          throwsA(isA<WalPackCorruptException>()),
        );
        final report = await reopened.verifyIntegrity();
        expect(report.isValid, isFalse);
        await reopened.close();
      },
    );

    test(
      'sealed COMT last frame with payload CRC mismatch quarantines to '
      '<path>.torn.<seq> and heals',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_torn_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/db.wpk';

        final pack = await WalPack.openFile(path);
        await pack.putChunk('k1', _utf8('first'), codecId: codecIdNone);
        await pack.putChunk('k2', _utf8('second'), codecId: codecIdNone);
        final frames = await pack.readWalFrames();
        final last = frames.last;
        await pack.close();
        if (!Platform.isWindows) {
          PosixFs.chmod(path, 384); // 0600
        }

        // Flip a payload bit in the last frame while header + COMT stay intact
        // (identical on disk to out-of-order power-loss page writeback).
        final bytes = File(path).readAsBytesSync();
        bytes[last.fileOffset + last.frameLength - frameTrailerSize - 2] ^=
            0x01;
        final expectedCut = Uint8List.fromList(
          bytes.sublist(last.fileOffset, last.fileOffset + last.frameLength),
        );
        File(path).writeAsBytesSync(bytes);

        // 1. autoRecoverTornTail: false refuses to open and leaves bytes alone.
        await expectLater(
          WalPack.openFile(
            path,
            options: const WalPackOptions(autoRecoverTornTail: false),
          ),
          throwsA(isA<WalPackCorruptException>()),
        );
        expect(File(path).lengthSync(), bytes.length);

        // 2. Default writable open quarantines the frame to <path>.torn.2 and
        // heals the container so writes resume cleanly.
        final healed = await WalPack.openFile(path);
        expect(healed.lastSeq, 1);
        expect(await healed.readChunk('k1'), equals(_utf8('first')));
        expect(healed.containsChunk('k2'), isFalse);
        expect(healed.stats.recoveredTornBytes, last.frameLength);
        expect(healed.stats.quarantinedTornBytes, last.frameLength);
        final qPath = healed.stats.quarantinedTailPath;
        expect(qPath, isNotNull);
        expect(qPath, endsWith('.torn.2'));
        final qFile = File(qPath!);
        expect(qFile.existsSync(), isTrue);
        expect(qFile.readAsBytesSync(), equals(expectedCut));
        if (!Platform.isWindows) {
          expect(qFile.statSync().mode & 0x1FF, 384);
        }

        // Container remains cleanly writable and valid.
        await healed.putChunk('k3', _utf8('third'));
        expect((await healed.verifyIntegrity()).isValid, isTrue);
        await healed.close();
      },
    );

    test(
      'skippable frames, compat superblock flags, frame extensions, and '
      'incompat/reserved flags',
      () async {
        final backend = MemoryStorageBackend();
        final pack = await WalPack.open(backend: backend);
        await pack.putChunk('k1', _utf8('v1'), codecId: codecIdNone);
        final bytesAfter1 = backend.toBytes();
        await pack.close();

        // Append a skippable frame at seq 2 directly onto the WAL tail.
        final skipBytes = buildSkippableFrameBytes(
          seq: 2,
          payload: _utf8('opaque-hint'),
        );
        final withSkipBackend = MemoryStorageBackend.fromBytes(
          Uint8List.fromList([...bytesAfter1, ...skipBytes]),
        );

        final withSkip = await WalPack.open(backend: withSkipBackend);
        expect(withSkip.lastSeq, 2);
        expect(await withSkip.readChunk('k1'), equals(_utf8('v1')));
        await withSkip.putChunk('k2', _utf8('v2'), codecId: codecIdNone);
        expect(withSkip.lastSeq, 3);
        expect((await withSkip.verifyIntegrity()).isValid, isTrue);
        await withSkip.close();

        // Unknown compatFlags tolerated; unknown incompatFlags -> unsupported.
        final compatSb = encodeSuperblock(
          const Superblock(
            formatVersion: walPackFormatVersion,
            compatFlags: 1 << 5,
            appId: null,
            generation: 1,
            tocOffset: superblockSize,
            tocLength: 0,
            tocCrc32: 0,
            walStartOffset: superblockSize + 16,
            baseSeq: 0,
            entryCount: 0,
            containerId: WalPackId(1, 1),
            snapshotId: WalPackId(2, 2),
          ),
        );
        expect(decodeSuperblock(compatSb).compatFlags, 1 << 5);

        final incompatSb = encodeSuperblock(
          const Superblock(
            formatVersion: walPackFormatVersion,
            incompatFlags: 1 << 0,
            appId: null,
            generation: 1,
            tocOffset: superblockSize,
            tocLength: 0,
            tocCrc32: 0,
            walStartOffset: superblockSize,
            baseSeq: 0,
            entryCount: 0,
            containerId: WalPackId(1, 1),
            snapshotId: WalPackId(2, 2),
          ),
        );
        expect(
          () => decodeSuperblock(incompatSb),
          throwsA(isA<WalPackUnsupportedException>()),
        );

        // Reserved upper 4 bits of ChunkMeta.flags -> unsupported in TOC.
        const badMeta = ChunkMeta(
          key: 'x',
          kind: chunkKindData,
          codecId: codecIdNone,
          flags: 0x1000,
          offset: superblockSize,
          storedLength: 1,
          rawLength: 1,
          payloadCrc32: 0,
          contentHash: ContentHash.zero,
          isInWal: false,
        );
        expect(
          () => decodeToc(encodeToc([badMeta]), 1),
          throwsA(isA<WalPackUnsupportedException>()),
        );

        // Metadata with frameFlagHasExtension is skipped cleanly.
        final extMeta = BinaryWriter()
          ..writeUint8(0) // opCount
          ..writeUint8(0) // putCount
          ..writeUint8(0) // delCount
          ..writeVarUint(4) // extLen = 4
          ..writeBytes(Uint8List.fromList([0xDE, 0xAD, 0xBE, 0xEF]));
        final decodedExt = tryDecodeFrameMetadata(
          metaBytes: extMeta.takeBytes(),
          payloadStartInFile: superblockSize + frameHeaderSize,
          payloadLen: 128,
          frameFlags: frameFlagHasExtension,
        );
        expect(decodedExt, isNotNull);
      },
    );
  });

  group('Fix #12 — IoMode matrix & concurrent reads on IoStorageBackend', () {
    for (final mode in IoMode.values) {
      test(
        'IoMode.${mode.name} handles CRUD, >256 KiB payloads, compact, '
        'concurrent reads',
        () async {
          final dir = Directory.systemTemp.createTempSync('wpk_iomode_');
          addTearDown(() => dir.deleteSync(recursive: true));
          final path = '${dir.path}/mode_${mode.name}.wpk';

          final backend = await IoStorageBackend.open(
            path,
            createIfMissing: true,
            readOnly: false,
            ioMode: mode,
          );
          final pack = await WalPack.open(
            backend: backend,
            options: WalPackOptions(lockStrategy: AdjacentLockStrategy(path)),
          );

          final large1 = _blob(300 * 1024, 3);
          final large2 = _blob(300 * 1024, 7);
          await pack.putChunk('l1', large1, codecId: codecIdNone);
          await pack.putChunk('l2', large2, codecId: codecIdNone);
          await pack.putChunk('s1', _utf8('small'));

          // Concurrent reads on IoStorageBackend must not throw pending-op.
          final results = await Future.wait([
            pack.readChunk('l1'),
            pack.readChunk('l2'),
            pack.readChunk('s1'),
            pack.readChunk('l1'),
          ]);
          expect(results[0], equals(large1));
          expect(results[1], equals(large2));
          expect(results[2], equals(_utf8('small')));
          expect(results[3], equals(large1));

          await pack.compact();
          expect((await pack.verifyIntegrity()).isValid, isTrue);
          await pack.close();
        },
      );
    }
  });

  group(
    'AsyncRwLock, computeContentHash, 2-tier index_store, LZ4, ergonomics',
    () {
      test(
        'cached readChunk completes while verifyIntegrity is paused on slow '
        'backend',
        () async {
          final inner = MemoryStorageBackend();
          final gate = Completer<void>();
          final slow = _GatedReadBackend(inner);
          final pack = await WalPack.open(
            backend: slow,
            options: const WalPackOptions(readCacheBytes: 1 << 20),
          );
          await pack.putChunk('hot', _utf8('cached-value'));
          // Warm cache.
          expect(await pack.readChunk('hot'), equals(_utf8('cached-value')));

          // Pause verifyIntegrity on backend.readAt.
          slow.gate = gate;
          final verifyFuture = pack.verifyIntegrity();
          await slow.hitGate.future;

          // Cached readChunk completes immediately without waiting for scan.
          final hotValue = await pack
              .readChunk('hot')
              .timeout(const Duration(milliseconds: 500));
          expect(hotValue, equals(_utf8('cached-value')));

          gate.complete();
          final report = await verifyFuture;
          expect(report.isValid, isTrue);
          await pack.close();
        },
      );

      test(
        'computeContentHash: false stores zero hash and never falsely skips '
        'skipIfUnchanged',
        () async {
          final pack = await WalPack.inMemory(
            options: const WalPackOptions(computeContentHash: false),
          );
          await pack.putChunk('k', _utf8('v1'));
          expect(pack.chunkMeta('k')!.contentHash, ContentHash.zero);

          // Different payload with skipIfUnchanged: true must NOT be skipped!
          final r2 = await pack.putChunk(
            'k',
            _utf8('v2'),
            skipIfUnchanged: true,
          );
          expect(r2, isA<CommitCommitted>());
          expect(await pack.readChunk('k'), equals(_utf8('v2')));
          await pack.close();
        },
      );

      test(
        '2-tier index_store stays exact across bulk 256-write and '
        '1-write+1-query workloads',
        () async {
          final pack = await WalPack.inMemory();
          final refInt = <String, int>{};
          final refStr = <String, String>{};

          await pack.commit((tx) {
            for (var i = 0; i < 2000; i++) {
              final key = 'k${i.toString().padLeft(4, '0')}';
              final score = (i * 37) % 1000;
              final tag = 'g${i % 20}';
              tx.putChunk(
                key,
                _utf8('v'),
                intIndexes: {'score': score},
                stringIndexes: {'tag': tag},
              );
              refInt[key] = score;
              refStr[key] = tag;
            }
          });
          await pack.compact();

          // (a) 10 rounds of 256 writes + query
          for (var round = 0; round < 10; round++) {
            await pack.commit((tx) {
              for (var j = 0; j < 256; j++) {
                final id = round * 256 + j;
                final key = 'd${id.toString().padLeft(4, '0')}';
                final score = (id * 19) % 1000;
                tx.putChunk(
                  key,
                  _utf8('d'),
                  intIndexes: {'score': score},
                  stringIndexes: {'tag': 'g${id % 20}'},
                );
                refInt[key] = score;
                refStr[key] = 'g${id % 20}';
              }
            });
            final actual = pack.queryIntIndex('score', min: 100, max: 110);
            final expected =
                refInt.entries
                    .where((e) => e.value >= 100 && e.value <= 110)
                    .toList()
                  ..sort((a, b) {
                    final c = a.value.compareTo(b.value);
                    return c != 0 ? c : a.key.compareTo(b.key);
                  });
            expect(actual, equals(expected.map((e) => e.key).toList()));
          }

          // (b) 500 rounds of 1 write + 1 query (cached pending 3-way merge)
          for (var i = 0; i < 500; i++) {
            final key = 'q${i.toString().padLeft(4, '0')}';
            final score = i % 50;
            await pack.putChunk(
              key,
              _utf8('q'),
              intIndexes: {'score': score},
              stringIndexes: {'tag': 'g0'},
            );
            refInt[key] = score;
            refStr[key] = 'g0';
            if (i % 50 == 49) {
              final gotKeys = pack.keysWithPrefix('q');
              expect(gotKeys.length, i + 1);
              final gotInt = pack.queryIntIndex('score', min: 0, max: 5);
              final expInt =
                  refInt.entries
                      .where((e) => e.value >= 0 && e.value <= 5)
                      .toList()
                    ..sort((a, b) {
                      final c = a.value.compareTo(b.value);
                      return c != 0 ? c : a.key.compareTo(b.key);
                    });
              expect(gotInt, equals(expInt.map((e) => e.key).toList()));
            }
          }
          await pack.close();
        },
      );

      test(
        'Lz4BlockCodec rejects absurd expansion ratio before allocating',
        () {
          final lz4 = Lz4BlockCodec();
          expect(
            () => lz4.decode(Uint8List.fromList([0x10, 0x41]), 1 << 28),
            throwsA(isA<WalPackCodecException>()),
          );
        },
      );

      test(
        'CommitResult helpers, copyWith, async errors, partial simulateCrash',
        () async {
          const opts = WalPackOptions(appId: 'ABCD', readCacheBytes: 1024);
          final cleared = opts.copyWith(appId: null, webSafeIntegers: true);
          expect(cleared.appId, isNull);
          expect(cleared.readCacheBytes, 1024);
          expect(cleared.webSafeIntegers, isTrue);

          final pack = await WalPack.inMemory();
          final c1 = await pack.putChunk('a', _utf8('1'));
          expect(c1.seq, 1);
          expect(c1.requireCommitted().seq, 1);
          expect(c1.throwIfConflict(), same(c1));

          final noOp = await pack.commit((_) {});
          expect(noOp.seq, 1);
          expect(noOp.throwIfConflict(), same(noOp));
          expect(noOp.requireCommitted, throwsStateError);

          final conflict = await pack.putChunk('b', _utf8('2'), expectedSeq: 0);
          expect(conflict, isA<CommitConflict>());
          expect(conflict.seq, 1);
          expect(
            conflict.requireCommitted,
            throwsA(isA<WalPackConflictException>()),
          );
          expect(
            conflict.throwIfConflict,
            throwsA(isA<WalPackConflictException>()),
          );

          // Async error consistency: invalid args return rejected Futures.
          final f1 = pack.appendOp(opType: -1, payload: Uint8List(0));
          final f2 = pack.appendOpWith(opType: -1, encode: (_) {});
          await expectLater(f1, throwsRangeError);
          await expectLater(f2, throwsRangeError);
          await pack.close();

          // simulateCrash(keepUnflushedBytes) produces a recoverable torn tail.
          final mem = MemoryStorageBackend(trackDurability: true);
          final p2 = await WalPack.open(
            backend: mem,
            options: const WalPackOptions(flushOnCommit: false),
          );
          await p2.putChunk('durable', _utf8('ok'), flush: true);
          await p2.putChunk('unflushed', _blob(200, 3), codecId: codecIdNone);
          mem.simulateCrash(keepUnflushedBytes: 25);

          final recovered = await WalPack.open(backend: mem);
          expect(recovered.containsChunk('durable'), isTrue);
          expect(recovered.containsChunk('unflushed'), isFalse);
          expect(recovered.stats.recoveredTornBytes, 25);
          expect((await recovered.verifyIntegrity()).isValid, isTrue);
          await recovered.close();
        },
      );
    },
  );

  group('Code-review & v0.3.0 follow-up regressions', () {
    test(
      '64-byte WLPK v1 file throws WalPackUnsupportedVersionException',
      () async {
        // Build a minimal 64-byte WLPK v1 header ("WLPK" + version=1).
        final v1 = Uint8List(64)
          ..[0] = superblockMagic0
          ..[1] = superblockMagic1
          ..[2] = superblockMagic2
          ..[3] = superblockMagic3
          ..[4] = 1
          ..[5] = 0;

        await expectLater(
          WalPack.inMemory(initialBytes: v1),
          throwsA(
            isA<WalPackUnsupportedVersionException>()
                .having((e) => e.foundVersion, 'foundVersion', 1)
                .having((e) => e.maxSupported, 'maxSupported', 2),
          ),
        );

        final dir = Directory.systemTemp.createTempSync('wpk_v1_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/legacy.wpk';
        File(path).writeAsBytesSync(v1);
        await expectLater(
          WalPack.openFile(path),
          throwsA(isA<WalPackUnsupportedVersionException>()),
        );

        // Also check _syncLocked and verifyIntegrity on a file replaced by v1.
        final mem = MemoryStorageBackend();
        final pack = await WalPack.open(backend: mem);
        await mem.truncate(0);
        await mem.writeSegmentsAt(0, [v1]);
        await expectLater(
          pack.sync(forceReopen: true),
          throwsA(isA<WalPackUnsupportedVersionException>()),
        );
        final report = await pack.verifyIntegrity();
        expect(report.isValid, isFalse);
        expect(
          report.errors.join(),
          contains('WalPackUnsupportedVersionException'),
        );
        await pack.close();
      },
    );

    test(
      'damaged frame followed by intact unsupported future frame is not '
      'truncated',
      () async {
        final backend = MemoryStorageBackend();
        final pack = await WalPack.open(backend: backend);
        await pack.putChunk('k1', _utf8('one'), codecId: codecIdNone);
        await pack.putChunk('k2', _utf8('two'), codecId: codecIdNone);
        final frames = await pack.readWalFrames();
        final baseBytes = backend.toBytes();
        await pack.close();

        // Append an intact future-version frame (unknown frameType=2) at seq 3.
        final futureFrame = BinaryWriter()
          ..writeUint8(walHeaderMagic0)
          ..writeUint8(walHeaderMagic1)
          ..writeUint8(walHeaderMagic2)
          ..writeUint8(walHeaderMagic3)
          ..writeUint8(2) // unsupported non-skippable frameType
          ..writeUint8(0)
          ..writeUint16(0, .little);
        writeSafeUint64(futureFrame, 3);
        futureFrame.writeUint32(4, .little);
        final hdrCrc = crc32c(futureFrame.toBytes(), 0, 20);
        futureFrame
          ..writeUint32(hdrCrc, .little)
          ..writeBytes(Uint8List.fromList([1, 2, 3, 4]));
        final payCrc = crc32c(Uint8List.fromList([1, 2, 3, 4]));
        futureFrame
          ..writeUint32(payCrc, .little)
          ..writeUint8(walTrailerMagic0)
          ..writeUint8(walTrailerMagic1)
          ..writeUint8(walTrailerMagic2)
          ..writeUint8(walTrailerMagic3);

        final combined = Uint8List.fromList([
          ...baseBytes,
          ...futureFrame.takeBytes(),
        ]);
        // Corrupt seq 2's header so _findLaterFrame must inspect seq 3.
        combined[frames[1].fileOffset + 2] ^= 0xFF;

        final checkBackend = MemoryStorageBackend.fromBytes(combined);
        await expectLater(
          WalPack.open(backend: checkBackend),
          throwsA(isA<WalPackCorruptException>()),
        );
        // Must NOT have truncated seq 3!
        expect(await checkBackend.length(), combined.length);
      },
    );

    test(
      'compaction sweeps dead-PID temp files without touching live-PID temps',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_sweep_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/c.wpk';
        final pack = await WalPack.openFile(path);
        await pack.putChunk('a', _utf8('v1'));

        final old = DateTime.now().subtract(const Duration(hours: 1));
        final deadTmp = File('$path.compact.99999999.0.tmp')
          ..writeAsStringSync('dead')
          ..setLastModifiedSync(old);
        final liveTmp = File('$path.compact.$pid.99.tmp')
          ..writeAsStringSync('live')
          ..setLastModifiedSync(old);

        await pack.compact();
        expect(deadTmp.existsSync(), isFalse);
        expect(liveTmp.existsSync(), isTrue);
        await pack.close();
      },
      testOn: 'linux || mac-os',
    );

    test(
      'decodeSuperblock enforces reserved zero bytes and printable ASCII appId',
      () {
        Uint8List reseal(Uint8List raw) {
          final crc = crc32c(raw, 0, superblockCrcOffset);
          ByteData.sublistView(
            raw,
          ).setUint32(superblockCrcOffset, crc, Endian.little);
          return raw;
        }

        // Non-zero reserved0 (bytes 10..11) rejected when no unknown compat.
        final badRes0 = encodeSuperblock(Superblock.initial())..[10] = 0x01;
        expect(
          () => decodeSuperblock(reseal(badRes0)),
          throwsA(isA<WalPackCorruptException>()),
        );

        // Non-zero reserved bytes (84..123) rejected when no unknown compat.
        final badResTail = encodeSuperblock(Superblock.initial())..[90] = 0x42;
        expect(
          () => decodeSuperblock(reseal(badResTail)),
          throwsA(isA<WalPackCorruptException>()),
        );

        // Non-zero reserved bytes ARE allowed with an unknown compatFlag.
        final compatWithExt = encodeSuperblock(
          const Superblock(
            formatVersion: walPackFormatVersion,
            compatFlags: 1 << 4,
            appId: null,
            generation: 1,
            tocOffset: superblockSize,
            tocLength: 0,
            tocCrc32: 0,
            walStartOffset: superblockSize,
            baseSeq: 0,
            entryCount: 0,
            containerId: WalPackId(1, 1),
            snapshotId: WalPackId(2, 2),
          ),
        )..[90] = 0x42;
        expect(decodeSuperblock(reseal(compatWithExt)).compatFlags, 1 << 4);

        // Partial-zero / non-printable appId rejected.
        final badAppId = encodeSuperblock(Superblock.initial())..[12] = 0x01;
        expect(
          () => decodeSuperblock(reseal(badAppId)),
          throwsA(isA<WalPackCorruptException>()),
        );
      },
    );

    test(
      'transient-handle reads see new peer keys and never mix generations',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_trans_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/t.wpk';

        final writer = await WalPack.openFile(path);
        await writer.putChunk('p/1', _utf8('gen1-a'));
        await writer.putChunk('p/2', _utf8('gen1-b'));

        final reader = await WalPack.open(
          backend: await IoStorageBackend.open(
            path,
            createIfMissing: false,
            readOnly: true,
            keepHandleOpen: false,
          ),
          options: WalPackOptions(
            readOnly: true,
            readCacheBytes: 1 << 20,
            lockStrategy: AdjacentLockStrategy(path, readOnly: true),
          ),
        );

        // Warm cache for p/1 ONLY (p/2 stays uncached).
        expect(await reader.readChunk('p/1'), equals(_utf8('gen1-a')));

        // Peer rewrites both p/1 and p/2 via compact(rewrite:) and adds p/3.
        await writer.compact(
          rewrite: (b) {
            b
              ..putChunk('p/1', _utf8('gen2-a'))
              ..putChunk('p/2', _utf8('gen2-b'))
              ..putChunk('p/3', _utf8('gen2-c'));
          },
        );

        // Batch read with p/1 (cached gen1) + p/2 (miss) must NOT return a
        // torn mix of gen1-a + gen2-b!
        final batch = await reader.readChunks(['p/1', 'p/2']);
        expect(batch['p/1'], equals(_utf8('gen2-a')));
        expect(batch['p/2'], equals(_utf8('gen2-b')));

        // Peer adds a brand-new prefix 'q/1' and compacts.
        await writer.putChunk('q/1', _utf8('fresh-q'));
        await writer.compact();
        expect(await reader.readChunk('q/1'), equals(_utf8('fresh-q')));
        final qPrefix = await reader.readPrefix('q/');
        expect(qPrefix['q/1'], equals(_utf8('fresh-q')));

        await reader.close();
        await writer.close();
      },
    );

    test(
      'compact(retainOpsAfterSeq:) rejects bit-rotted retained op before swap',
      () async {
        final mem = MemoryStorageBackend();
        final pack = await WalPack.open(backend: mem);
        await pack.commit((tx) {
          tx
            ..putChunk('big', _blob(80 * 1024, 3), codecId: codecIdNone)
            ..appendOp(opType: 5, payload: _utf8('op-payload-bytes'));
        });
        await pack.putChunk('tail', _utf8('ok'));
        final frames = await pack.readWalFrames();
        final opOffset = frames.first.ops.single.fileOffset;

        // Flip a byte inside the retained op on disk; compact must fail BEFORE
        // replacing the container instead of writing an unopenable file.
        mem.bytesView()[opOffset + 2] ^= 0x01;
        await expectLater(
          pack.compact(retainOpsAfterSeq: 0),
          throwsA(isA<WalPackCorruptException>()),
        );
        expect(pack.generation, 1);
        await pack.close();
      },
    );

    test(
      'dangling symlinks are safe in createPrivateTempFile and '
      'canonicalizePath',
      () {
        final dir = Directory.systemTemp.createTempSync('wpk_sym_');
        addTearDown(() => dir.deleteSync(recursive: true));

        // 1. Dangling symlink at a temp path is unlinked cleanly without
        // creating the symlink target.
        final victim = '${dir.path}/victim.txt';
        final tmpLink = '${dir.path}/temp.tmp';
        Link(tmpLink).createSync(victim);
        PosixFs.createPrivateTempFile(tmpLink);
        expect(File(victim).existsSync(), isFalse);
        expect(FileSystemEntity.isLinkSync(tmpLink), isFalse);
        expect(File(tmpLink).existsSync(), isTrue);

        // 2. Dangling symlink to a not-yet-created container resolves to the
        // same canonical path before and after creation.
        final realPath = '${dir.path}/real.wpk';
        final linkPath = '${dir.path}/link.wpk';
        Link(linkPath).createSync('real.wpk');
        final beforeCreate = canonicalizePath(linkPath);
        File(realPath).writeAsBytesSync(Uint8List(0));
        final afterCreate = canonicalizePath(linkPath);
        expect(beforeCreate, equals(afterCreate));
      },
      testOn: 'linux || mac-os',
    );
  });
}

final class _GatedReadBackend implements StorageBackend {
  _GatedReadBackend(this.inner);

  final StorageBackend inner;
  Completer<void>? gate;
  final hitGate = Completer<void>();

  @override
  Future<int> length() => inner.length();

  @override
  Future<Uint8List> readAt(int offset, int length) async {
    final g = gate;
    if (g != null && !g.isCompleted) {
      if (!hitGate.isCompleted) {
        hitGate.complete();
      }
      await g.future;
    }
    return inner.readAt(offset, length);
  }

  @override
  Future<void> writeSegmentsAt(int offset, List<Uint8List> segments) =>
      inner.writeSegmentsAt(offset, segments);

  @override
  Future<void> truncate(int newLength) => inner.truncate(newLength);

  @override
  Future<void> flush() => inner.flush();

  @override
  Future<void> atomicReplace(
    Future<void> Function(StorageBackend temp) buildTemp,
  ) => inner.atomicReplace(buildTemp);

  @override
  Future<void> reopen() => inner.reopen();

  @override
  Future<void> close() => inner.close();
}

final class _FailSwapAndReopenBackend implements AtomicSwapLifecycleBackend {
  _FailSwapAndReopenBackend(this.inner);

  final MemoryStorageBackend inner;
  var arm = false;
  var _failReopen = false;

  @override
  Future<int> length() => inner.length();

  @override
  Future<Uint8List> readAt(int offset, int length) =>
      inner.readAt(offset, length);

  @override
  Future<void> writeSegmentsAt(int offset, List<Uint8List> segments) =>
      inner.writeSegmentsAt(offset, segments);

  @override
  Future<void> truncate(int newLength) => inner.truncate(newLength);

  @override
  Future<void> flush() => inner.flush();

  @override
  Future<void> atomicReplace(
    Future<void> Function(StorageBackend temp) buildTemp,
  ) => atomicReplaceWithHooks(buildTemp);

  @override
  Future<void> atomicReplaceWithHooks(
    Future<void> Function(StorageBackend temp) buildTemp, {
    void Function()? onBeforeSwap,
    void Function()? onAfterSwap,
  }) async {
    await inner.atomicReplaceWithHooks(
      buildTemp,
      onBeforeSwap: onBeforeSwap,
      onAfterSwap: onAfterSwap,
    );
    if (arm) {
      arm = false;
      _failReopen = true;
      throw const InjectedFaultException('Simulated post-swap failure');
    }
  }

  @override
  Future<void> reopen() async {
    if (_failReopen) {
      _failReopen = false;
      throw const InjectedFaultException('Simulated post-swap reopen failure');
    }
    await inner.reopen();
  }

  @override
  Future<void> close() => inner.close();
}

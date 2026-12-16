@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/src/format/superblock.dart';
import 'package:walpack/src/format/toc.dart';
import 'package:walpack/src/io/posix_fs.dart';
import 'package:walpack/walpack.dart';
import 'package:walpack/walpack_io.dart';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

Uint8List _blob(int length, int seed) => Uint8List.fromList(
  List<int>.generate(length, (i) => (i * seed + 7) & 0xFF),
);

/// Builds an in-memory container with [count] single-put frames and returns
/// its bytes plus the WAL frame layout.
Future<({Uint8List bytes, List<WalFrame> frames})> _packWithFrames(
  int count,
) async {
  final backend = MemoryStorageBackend();
  final pack = await WalPack.open(backend: backend);
  for (var i = 0; i < count; i++) {
    await pack.putChunk('k$i', _utf8('value-$i'), codecId: codecIdNone);
  }
  final frames = await pack.readWalFrames();
  await pack.close();
  return (bytes: backend.toBytes(), frames: frames);
}

/// Rewrites header byte [index] of the frame at [frameOffset] and re-seals
/// the header CRC so the header itself stays "intact".
void _patchHeaderByte(Uint8List bytes, int frameOffset, int index, int value) {
  bytes[frameOffset + index] = value;
  final crc = crc32c(bytes, frameOffset, frameOffset + 20);
  ByteData.sublistView(bytes).setUint32(frameOffset + 20, crc, Endian.little);
}

void main() {
  group('Write-time frame limits', () {
    test('oversized commit is rejected before any byte is written', () async {
      final backend = MemoryStorageBackend();
      const options = WalPackOptions(
        limits: WalPackLimits(maxFramePayloadBytes: 1000),
      );
      final pack = await WalPack.open(backend: backend, options: options);
      final before = await backend.length();

      await expectLater(
        pack.commit((tx) {
          tx
            ..putChunk('a', _blob(600, 3), codecId: codecIdNone)
            ..putChunk('b', _blob(600, 5), codecId: codecIdNone);
        }),
        throwsArgumentError,
      );
      expect(await backend.length(), before);
      expect(pack.lastSeq, 0);

      // A transaction within limits still commits and survives reopen.
      await pack.putChunk('a', _blob(600, 3), codecId: codecIdNone);
      await pack.close();

      final reopened = await WalPack.inMemory(
        initialBytes: backend.toBytes(),
        options: options,
      );
      expect(reopened.chunkCount, 1);
      expect(reopened.stats.recoveredTornBytes, 0);
      await reopened.close();
    });

    test('appendOp fast path enforces maxFramePayloadBytes', () async {
      final pack = await WalPack.inMemory(
        options: const WalPackOptions(
          limits: WalPackLimits(maxFramePayloadBytes: 100),
        ),
      );
      await expectLater(
        pack.appendOp(opType: 1, payload: _blob(200, 1)),
        throwsArgumentError,
      );
      await pack.close();
    });
  });

  group('Mid-WAL corruption is never truncated', () {
    test('payload bit flip in a middle frame refuses writable open', () async {
      final (:bytes, :frames) = await _packWithFrames(5);
      final victim = frames[1];
      bytes[victim.fileOffset + victim.frameLength - 12] ^= 0x01;

      final backend = MemoryStorageBackend.fromBytes(bytes);
      await expectLater(
        WalPack.open(backend: backend),
        throwsA(isA<WalPackCorruptException>()),
      );
      // Nothing was truncated: the intact frames 3..5 are still on disk.
      expect(await backend.length(), bytes.length);

      final salvage = await WalPack.inMemory(
        initialBytes: bytes,
        options: const WalPackOptions(readOnly: true),
      );
      expect(salvage.chunkCount, 1);
      expect(salvage.walCorruption, isNotNull);
      expect(await salvage.readChunk('k0'), _utf8('value-0'));
      await salvage.close();
    });

    test('garbage header in a middle frame refuses writable open', () async {
      final (:bytes, :frames) = await _packWithFrames(4);
      bytes[frames[1].fileOffset + 2] ^= 0xFF; // break magic
      await expectLater(
        WalPack.inMemory(initialBytes: bytes),
        throwsA(isA<WalPackCorruptException>()),
      );
    });

    test('intact last frame with unknown flags is not truncated', () async {
      final (:bytes, :frames) = await _packWithFrames(3);
      _patchHeaderByte(bytes, frames.last.fileOffset, 5, 0x81);
      final backend = MemoryStorageBackend.fromBytes(bytes);
      await expectLater(
        WalPack.open(backend: backend),
        throwsA(isA<WalPackUnsupportedException>()),
      );
      expect(await backend.length(), bytes.length);
    });

    test('frame above the reader limit is reported, not truncated', () async {
      final (:bytes, frames: _) = await _packWithFrames(3);
      final backend = MemoryStorageBackend.fromBytes(bytes);
      await expectLater(
        WalPack.open(
          backend: backend,
          options: const WalPackOptions(
            limits: WalPackLimits(maxFramePayloadBytes: 8),
          ),
        ),
        throwsA(isA<WalPackCorruptException>()),
      );
      expect(await backend.length(), bytes.length);
    });

    test('genuinely torn tail is still healed', () async {
      final (:bytes, :frames) = await _packWithFrames(5);
      final cut = frames.last.fileOffset + frames.last.frameLength ~/ 2;
      final pack = await WalPack.inMemory(
        initialBytes: Uint8List.sublistView(bytes, 0, cut),
      );
      expect(pack.chunkCount, 4);
      expect(pack.stats.recoveredTornBytes, greaterThan(0));
      expect(pack.walCorruption, isNull);
      await pack.close();
    });

    test('verifyIntegrity reports mid-WAL corruption', () async {
      final backend = MemoryStorageBackend();
      final pack = await WalPack.open(backend: backend);
      for (var i = 0; i < 3; i++) {
        await pack.putChunk('k$i', _utf8('v$i'), codecId: codecIdNone);
      }
      final frames = await pack.readWalFrames();
      final bytes = backend.bytesView();
      bytes[frames[0].fileOffset + frames[0].frameLength - 12] ^= 0x01;
      final report = await pack.verifyIntegrity();
      expect(report.isValid, isFalse);
      expect(report.errors.join(), contains('Corrupt WAL frame'));
      await pack.close();
    });
  });

  group('Builder callbacks', () {
    test('async commit callback is rejected', () async {
      final pack = await WalPack.inMemory();
      await expectLater(
        pack.commit((tx) async {
          await Future<void>.delayed(Duration.zero);
          tx.putChunk('x', _utf8('lost'));
        }),
        throwsArgumentError,
      );
      expect(pack.chunkCount, 0);
      await pack.close();
    });

    test('builder used after the callback returned throws', () async {
      final pack = await WalPack.inMemory();
      late CommitBuilder leaked;
      await pack.commit((tx) => leaked = tx);
      expect(() => leaked.putChunk('x', _utf8('late')), throwsStateError);
      await pack.close();
    });

    test('async compaction rewrite is rejected', () async {
      final pack = await WalPack.inMemory();
      await pack.putChunk('a', _utf8('a'));
      await expectLater(
        pack.compact(
          rewrite: (b) async {
            await Future<void>.delayed(Duration.zero);
            b.deleteChunk('a');
          },
        ),
        throwsArgumentError,
      );
      expect(pack.containsChunk('a'), isTrue);
      await pack.close();
    });
  });

  group('Compaction', () {
    test('compacts an empty container and a fully deleted one', () async {
      final pack = await WalPack.inMemory();
      await pack.compact();
      await pack.putChunk('a', _utf8('a'));
      await pack.deleteChunk('a');
      final stats = await pack.compact();
      expect(stats.chunkCount, 0);
      expect((await pack.verifyIntegrity()).isValid, isTrue);
      await pack.close();
    });

    test('failing auto-compaction does not fail the durable commit', () async {
      final faulty = FaultInjectionBackend(MemoryStorageBackend());
      final pack = await WalPack.open(
        backend: faulty,
        options: const WalPackOptions(
          compactionPolicy: CompactionPolicy.auto(maxWalFrames: 1),
        ),
      );
      faulty.failBeforeAtomicSwap = true;
      final result = await pack.putChunk('a', _utf8('a'));
      expect(result, isA<CommitCommitted>());
      final committed = result as CommitCommitted;
      expect(committed.autoCompactionError, isA<InjectedFaultException>());
      expect(await pack.readChunk('a'), _utf8('a'));
      await pack.close();
    });

    test('stats.walChunkCount stays exact across mutations', () async {
      final pack = await WalPack.inMemory();
      int manualCount() => pack.chunks.where((m) => m.isInWal).length;
      await pack.putChunk('a', _utf8('1'));
      await pack.putChunk('a', _utf8('2'));
      await pack.putChunk('b', _utf8('3'));
      expect(pack.stats.walChunkCount, manualCount());
      await pack.compact();
      expect(pack.stats.walChunkCount, 0);
      await pack.putChunk('a', _utf8('4'));
      await pack.deleteChunk('b');
      expect(pack.stats.walChunkCount, manualCount());
      await pack.close();
    });
  });

  group('Options validation', () {
    test('rejects invalid options up front', () async {
      Future<void> rejects(WalPackOptions options, Matcher matcher) =>
          expectLater(WalPack.inMemory(options: options), throwsA(matcher));

      await rejects(
        const WalPackOptions(minCompressBytes: -1),
        isA<RangeError>(),
      );
      await rejects(
        const WalPackOptions(defaultCodecId: 200),
        isA<ArgumentError>(),
      );
      await rejects(
        const WalPackOptions(
          compactionPolicy: CompactionPolicy.auto(maxWalFrames: 0),
        ),
        isA<RangeError>(),
      );
      await rejects(
        const WalPackOptions(
          compactionPolicy: CompactionPolicy.auto(maxWalRatio: double.nan),
        ),
        isA<RangeError>(),
      );
      await rejects(
        const WalPackOptions(limits: WalPackLimits(maxKeyLength: -1)),
        isA<RangeError>(),
      );
    });
  });

  group('Format hardening', () {
    test('decodeToc rejects offsets that would overflow', () {
      const meta = ChunkMeta(
        key: 'x',
        kind: chunkKindData,
        codecId: codecIdNone,
        flags: 0,
        offset: 0x7FFFFFFFFFFFFFFF,
        storedLength: 1,
        rawLength: 1,
        payloadCrc32: 0,
        contentHash: ContentHash.zero,
        isInWal: false,
      );
      expect(
        () => decodeToc(encodeToc([meta]), 1, expectedTocOffset: 1000),
        throwsA(isA<WalPackCorruptException>()),
      );
    });

    test('decodeSuperblock rejects a negative (>= 2^63) baseSeq', () {
      final bytes = encodeSuperblock(Superblock.initial())
        ..fillRange(56, 64, 0xFF);
      final crc = crc32c(bytes, 0, superblockCrcOffset);
      ByteData.sublistView(
        bytes,
      ).setUint32(superblockCrcOffset, crc, Endian.little);
      expect(
        () => decodeSuperblock(bytes),
        throwsA(isA<WalPackCorruptException>()),
      );
    });

    test('LZ4 accepts the reference encoding of empty input', () {
      expect(Lz4BlockCodec().decode(Uint8List.fromList([0]), 0), isEmpty);
    });
  });

  group('MemoryStorageBackend', () {
    test('empty write never extends the container', () async {
      final backend = MemoryStorageBackend();
      await backend.writeSegmentsAt(100, const []);
      await backend.writeSegmentsAt(100, [Uint8List(0)]);
      expect(await backend.length(), 0);
    });

    test('simulateCrash discards unflushed commits only', () async {
      final backend = MemoryStorageBackend(trackDurability: true);
      final pack = await WalPack.open(backend: backend);
      await pack.putChunk('durable', _utf8('d'));
      await pack.putChunk('volatile', _utf8('v'), flush: false);
      backend.simulateCrash();

      final reopened = await WalPack.open(backend: backend);
      expect(reopened.containsChunk('durable'), isTrue);
      expect(reopened.containsChunk('volatile'), isFalse);
      await reopened.close();
    });
  });

  group('Native file backend', () {
    late Directory tempDir;
    setUp(() => tempDir = Directory.systemTemp.createTempSync('wpk_audit_'));
    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('default lock lives next to the container', () async {
      final path = '${tempDir.path}/a.wpk';
      final pack = await WalPack.openFile(path);
      await pack.putChunk('a', _utf8('a'));
      expect(File('$path.lock').existsSync(), isTrue);
      await pack.close();
    });

    test(
      'compaction keeps permissions and symlinks, sweeps stale temps',
      () async {
        final real = '${tempDir.path}/real.wpk';
        final link = '${tempDir.path}/link.wpk';
        final pack0 = await WalPack.openFile(real);
        await pack0.putChunk('a', _utf8('a'));
        await pack0.close();
        Link(link).createSync(real);
        PosixFs.chmod(real, 384); // 0600
        final stale = File('$real.compact.99999.0.tmp')
          ..writeAsStringSync('x')
          ..setLastModifiedSync(
            DateTime.now().subtract(const Duration(hours: 1)),
          );

        final pack = await WalPack.openFile(link);
        await pack.putChunk('b', _utf8('b'));
        await pack.compact();
        await pack.close();

        expect(FileSystemEntity.isLinkSync(link), isTrue);
        expect(File(real).statSync().mode & 0x1FF, 384);
        expect(stale.existsSync(), isFalse);

        final reopened = await WalPack.openFile(real);
        expect(reopened.chunkCount, 2);
        await reopened.close();
      },
      testOn: 'linux || mac-os',
    );

    test('peer compact(rewrite:) is reported as an OCC conflict', () async {
      final path = '${tempDir.path}/occ.wpk';
      final a = await WalPack.openFile(path);
      final b = await WalPack.openFile(path);
      await a.putChunk('x', _utf8('1'));
      final seenSeq = a.lastSeq;
      await b.sync();
      // Rewrites data without advancing lastSeq.
      await b.compact(rewrite: (builder) => builder.deleteChunk('x'));
      expect(b.lastSeq, seenSeq);

      final result = await a.putChunk(
        'y',
        _utf8('2'),
        expectedSeq: seenSeq,
      );
      expect(result, isA<CommitConflict>());
      expect((result as CommitConflict).wasCompacted, isTrue);
      expect(a.containsChunk('x'), isFalse);
      await a.close();
      await b.close();
    });

    test(
      'verifyIntegrity reports a corrupt superblock instead of throwing',
      () async {
        final path = '${tempDir.path}/sb.wpk';
        final pack = await WalPack.openFile(path);
        await pack.putChunk('a', _utf8('a'));
        File(path).openSync(mode: FileMode.append)
          ..setPositionSync(0)
          ..writeFromSync(Uint8List(8))
          ..closeSync();
        final report = await pack.verifyIntegrity();
        expect(report.isValid, isFalse);
        await pack.close();
      },
    );

    test('cached batch reads skip the lock on transient handles', () async {
      final path = '${tempDir.path}/cache.wpk';
      final writer = await WalPack.openFile(path);
      await writer.putChunk('a', _utf8('a'));
      await writer.putChunk('b', _utf8('b'));
      await writer.close();

      final lock = _CountingLock(AdjacentLockStrategy(path));
      final reader = await WalPack.open(
        backend: await IoStorageBackend.open(
          path,
          createIfMissing: false,
          readOnly: false,
          keepHandleOpen: false,
        ),
        options: WalPackOptions(lockStrategy: lock, readCacheBytes: 1 << 20),
      );
      expect(await reader.readChunks(['a', 'b']), hasLength(2));
      final afterMiss = lock.sharedAcquisitions;
      expect(await reader.readChunks(['a', 'b']), hasLength(2));
      expect(lock.sharedAcquisitions, afterMiss);
      await reader.close();
    });

    test(
      'read-only open works in a read-only directory without a lock file',
      () async {
        final dir = Directory('${tempDir.path}/ro')..createSync();
        final path = '${dir.path}/c.wpk';
        final writer = await WalPack.openFile(path);
        await writer.putChunk('a', _utf8('a'));
        await writer.close();
        File('$path.lock').deleteSync();
        PosixFs.chmod(dir.path, 365); // 0555
        addTearDown(() => PosixFs.chmod(dir.path, 493)); // 0755

        final reader = await WalPack.openFile(
          path,
          options: const WalPackOptions(readOnly: true),
        );
        expect(await reader.readChunk('a'), _utf8('a'));
        await reader.close();
      },
      testOn: 'linux || mac-os',
    );

    test('transient-handle reader follows a peer compaction', () async {
      final path = '${tempDir.path}/win.wpk';
      final writer = await WalPack.openFile(path);
      for (var i = 0; i < 20; i++) {
        await writer.putChunk('k$i', _blob(300, i + 1), codecId: codecIdNone);
      }

      final readerBackend = await IoStorageBackend.open(
        path,
        createIfMissing: false,
        readOnly: true,
        keepHandleOpen: false,
      );
      final reader = await WalPack.open(
        backend: readerBackend,
        options: WalPackOptions(
          readOnly: true,
          lockStrategy: AdjacentLockStrategy(path, readOnly: true),
        ),
      );

      // Overwrite then compact so offsets in the reader's view become stale.
      for (var i = 0; i < 10; i++) {
        await writer.deleteChunk('k$i');
      }
      await writer.compact();

      expect(await reader.readChunk('k15'), _blob(300, 16));
      expect(await reader.readChunk('k3'), isNull);
      await reader.close();
      await writer.close();
    });
  });
}

final class _CountingLock implements SnapshotIdentityLockStrategy {
  _CountingLock(this.inner);

  final AdjacentLockStrategy inner;
  var sharedAcquisitions = 0;

  @override
  Future<T> withSharedLock<T>(Future<T> Function() action) {
    sharedAcquisitions++;
    return inner.withSharedLock(action);
  }

  @override
  Future<T> withExclusiveLock<T>(Future<T> Function() action) =>
      inner.withExclusiveLock(action);

  @override
  LockSnapshotState readSnapshotStateSync() => inner.readSnapshotStateSync();

  @override
  void writeSnapshotStateSync({
    required int committed,
    required int pending,
    required WalPackId containerId,
    required WalPackId snapshotId,
  }) => inner.writeSnapshotStateSync(
    committed: committed,
    pending: pending,
    containerId: containerId,
    snapshotId: snapshotId,
  );

  @override
  Future<void> close() => inner.close();
}

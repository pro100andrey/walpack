import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/src/format/constants.dart';
import 'package:walpack/src/format/superblock.dart';
import 'package:walpack/testing.dart';
import 'package:walpack/walpack.dart';
import 'package:walpack/walpack_io.dart';

Uint8List _utf8(String text) => Uint8List.fromList(utf8.encode(text));

Uint8List _resealSuperblock(Uint8List raw) {
  final crc = crc32c(raw, 0, superblockCrcOffset);
  ByteData.sublistView(raw).setUint32(superblockCrcOffset, crc, Endian.little);
  return raw;
}

/// Builds a fresh container at [targetPath], commits [chunks] (one per tx),
/// optionally compacts [compactCount] times, and closes it.
Future<({WalPackId containerId, WalPackId snapshotId, int gen, int seq})>
_buildContainerFile(
  String targetPath, {
  required Map<String, String> chunks,
  int compactCount = 0,
  String? appId,
}) async {
  final pack = await WalPack.openFile(
    targetPath,
    options: WalPackOptions(appId: appId),
  );
  try {
    for (final entry in chunks.entries) {
      await pack.putChunk(entry.key, _utf8(entry.value));
    }
    for (var i = 0; i < compactCount; i++) {
      await pack.compact();
    }
    return (
      containerId: pack.containerId,
      snapshotId: pack.snapshotId,
      gen: pack.generation,
      seq: pack.lastSeq,
    );
  } finally {
    await pack.close();
  }
}

void main() {
  group('WalPackId & Superblock identity', () {
    test('WalPackId masks unsigned 32-bit halves and never generates zero', () {
      const id = WalPackId(0xDEADBEEF, 0x01234567);
      expect(id.lo, 0xDEADBEEF);
      expect(id.hi, 0x01234567);
      expect(id.isZero, isFalse);
      expect(id.toHex(), '01234567deadbeef');
      expect(id.toString(), 'WalPackId(01234567deadbeef)');
      expect(WalPackId.zero.isZero, isTrue);
      expect(WalPackId.zero.toHex(), '0000000000000000');

      const masked = WalPackId(-1, -1);
      expect(masked.lo, 0xFFFFFFFF);
      expect(masked.hi, 0xFFFFFFFF);
      expect(masked.toHex(), 'ffffffffffffffff');

      final rng = Random(42);
      final seen = <WalPackId>{};
      for (var i = 0; i < 64; i++) {
        final generated = WalPackId.random(rng);
        expect(generated.isZero, isFalse);
        expect(generated.toHex().length, 16);
        seen.add(generated);
      }
      expect(seen.length, 64);
    });

    test(
      'containerId persists across compactions while snapshotId rotates',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_id_rotate_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/doc.wpk';

        final pack = await WalPack.openFile(path);
        final initialCid = pack.containerId;
        final initialSid = pack.snapshotId;
        expect(initialCid.isZero, isFalse);
        expect(initialSid.isZero, isFalse);
        expect(pack.stats.containerId, initialCid);
        expect(pack.stats.snapshotId, initialSid);

        await pack.putChunk('a', _utf8('v1'));
        final stats2 = await pack.compact();
        expect(pack.containerId, initialCid);
        expect(stats2.containerId, initialCid);
        expect(pack.snapshotId, isNot(initialSid));
        expect(pack.snapshotId.isZero, isFalse);
        expect(stats2.snapshotId, pack.snapshotId);

        final sid2 = pack.snapshotId;
        await pack.putChunk('b', _utf8('v2'));
        await pack.compact();
        expect(pack.containerId, initialCid);
        expect(pack.snapshotId, isNot(sid2));
        expect(pack.snapshotId, isNot(initialSid));

        await pack.close();
      },
    );
  });

  group('External replacement, rollback & live watch (ticket matrix)', () {
    test(
      '1. rm -f + recreate + commit + compact reaching identical generation '
      'and lastSeq triggers SyncCompacted(wasReplaced: true) on sync/watch',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_rm_rebuild_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/project.wpk';

        final initial = await _buildContainerFile(
          path,
          chunks: {'page/1': 'old-v1', 'meta': 'old-meta'},
          compactCount: 2,
        );
        expect(initial.gen, 3);
        expect(initial.seq, 2);

        final openForSync = await WalPack.openFile(
          path,
          options: const WalPackOptions(readCacheBytes: 1 << 20),
        );
        final openForWatch = await WalPack.openFile(
          path,
          options: const WalPackOptions(readCacheBytes: 1 << 20),
        );
        addTearDown(() async {
          if (!openForSync.isClosed) {
            await openForSync.close();
          }
          if (!openForWatch.isClosed) {
            await openForWatch.close();
          }
        });

        expect(await openForSync.readChunk('page/1'), _utf8('old-v1'));
        expect(await openForWatch.readChunk('page/1'), _utf8('old-v1'));

        var sawReplaced = false;
        final watchConverged = Completer<void>();
        final watchErrors = <Object>[];
        final sub = openForWatch
            .watch(interval: const Duration(milliseconds: 40))
            .listen((event) {
              if (event is SyncCompacted && event.wasReplaced) {
                sawReplaced = true;
              }
              if (sawReplaced &&
                  openForWatch.generation == 3 &&
                  openForWatch.lastSeq == 2 &&
                  !watchConverged.isCompleted) {
                watchConverged.complete();
              }
            }, onError: watchErrors.add);
        addTearDown(sub.cancel);

        // Build script deletes and rebuilds from scratch to the exact same
        // generation (3) and lastSeq (2).
        File(path).deleteSync();
        final rebuilt = await _buildContainerFile(
          path,
          chunks: {'page/1': 'new-v2-completely-different', 'meta': 'new-m'},
          compactCount: 2,
        );
        expect(rebuilt.gen, initial.gen);
        expect(rebuilt.seq, initial.seq);
        expect(rebuilt.containerId, isNot(initial.containerId));

        final syncRes = await openForSync.sync();
        expect(syncRes, isA<SyncCompacted>());
        final compacted = syncRes as SyncCompacted;
        expect(compacted.generation, 3);
        expect(compacted.seq, 2);
        expect(compacted.wasReplaced, isTrue);
        expect(openForSync.containerId, rebuilt.containerId);
        expect(
          await openForSync.readChunk('page/1'),
          _utf8('new-v2-completely-different'),
        );

        await watchConverged.future.timeout(const Duration(seconds: 5));
        expect(sawReplaced, isTrue);
        expect(openForWatch.generation, 3);
        expect(openForWatch.lastSeq, 2);
        expect(openForWatch.containerId, rebuilt.containerId);
        expect(watchErrors, isEmpty);
        expect(
          await openForWatch.readChunk('page/1'),
          _utf8('new-v2-completely-different'),
        );
      },
    );

    test(
      '2. atomic rename() of foreign container with identical generation and '
      'file length without touching .lock triggers SyncCompacted(wasReplaced)',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_mv_same_len_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final pathA = '${dir.path}/live.wpk';
        final pathB = '${dir.path}/other.wpk';

        await _buildContainerFile(
          pathA,
          chunks: {'k': 'AAAA1111'},
          compactCount: 1,
        );
        await _buildContainerFile(
          pathB,
          chunks: {'k': 'BBBB2222'},
          compactCount: 1,
        );
        expect(File(pathA).lengthSync(), File(pathB).lengthSync());

        final handle = await WalPack.openFile(
          pathA,
          options: const WalPackOptions(readCacheBytes: 1 << 20),
        );
        final watcher = await WalPack.openFile(
          pathA,
          options: const WalPackOptions(readCacheBytes: 1 << 20),
        );
        addTearDown(() async {
          await handle.close();
          await watcher.close();
        });

        expect(await handle.readChunk('k'), _utf8('AAAA1111'));
        expect(await watcher.readChunk('k'), _utf8('AAAA1111'));

        final watchHit = Completer<SyncCompacted>();
        final sub = watcher
            .watch(interval: const Duration(milliseconds: 40))
            .listen((event) {
              if (event is SyncCompacted && !watchHit.isCompleted) {
                watchHit.complete(event);
              }
            });
        addTearDown(sub.cancel);

        // External `mv other.wpk live.wpk` without touching `live.wpk.lock`.
        File(pathB).renameSync(pathA);

        final res = await handle.sync();
        expect(res, isA<SyncCompacted>());
        expect((res as SyncCompacted).wasReplaced, isTrue);
        expect(await handle.readChunk('k'), _utf8('BBBB2222'));

        final wEvent = await watchHit.future.timeout(
          const Duration(seconds: 5),
        );
        expect(wEvent.wasReplaced, isTrue);
        expect(await watcher.readChunk('k'), _utf8('BBBB2222'));
      },
    );

    test(
      '3a. in-place overwrite of same inode with different Superblock without '
      'touching .lock triggers SyncCompacted(wasReplaced: true)',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_inplace_sb_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final pathA = '${dir.path}/live.wpk';
        final pathB = '${dir.path}/other.wpk';

        await _buildContainerFile(
          pathA,
          chunks: {'doc': 'alpha-111'},
          compactCount: 1,
        );
        await _buildContainerFile(
          pathB,
          chunks: {'doc': 'omega-999'},
          compactCount: 1,
        );
        final bytesB = File(pathB).readAsBytesSync();

        final handle = await WalPack.openFile(pathA);
        addTearDown(handle.close);
        expect(await handle.readChunk('doc'), _utf8('alpha-111'));

        // Overwrite the exact same inode in place (simulates `cp other live`).
        final raf = File(pathA).openSync(mode: FileMode.writeOnly);
        try {
          raf
            ..writeFromSync(bytesB)
            ..flushSync();
        } finally {
          raf.closeSync();
        }

        final res = await handle.sync();
        expect(res, isA<SyncCompacted>());
        expect((res as SyncCompacted).wasReplaced, isTrue);
        expect(await handle.readChunk('doc'), _utf8('omega-999'));
      },
    );

    test(
      '3b. in-place WAL rollback (same Superblock, shorter valid WAL tail) '
      'reloads cleanly with SyncCompacted(wasReplaced: true), while corrupt '
      'truncation still throws WalPackCorruptException',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_wal_rollback_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/repo.wpk';

        final writer = await WalPack.openFile(path);
        await writer.putChunk('k1', _utf8('step-1'));
        await writer.compact();
        await writer.putChunk('k2', _utf8('step-2'));
        final backupAtSeq2 = File(path).readAsBytesSync();

        await writer.putChunk('k3', _utf8('step-3'));
        await writer.putChunk('k4', _utf8('step-4'));
        expect(writer.lastSeq, 4);

        final reader = await WalPack.openFile(
          path,
          options: const WalPackOptions(readOnly: true),
        );
        addTearDown(() async {
          await reader.close();
          await writer.close();
        });
        expect(reader.lastSeq, 4);
        expect(await reader.readChunk('k4'), _utf8('step-4'));

        // `git restore` / `cp backup repo.wpk` on the same inode.
        final raf = File(path).openSync(mode: FileMode.writeOnly);
        try {
          raf
            ..writeFromSync(backupAtSeq2)
            ..flushSync();
        } finally {
          raf.closeSync();
        }

        final res = await reader.sync();
        expect(res, isA<SyncCompacted>());
        final compacted = res as SyncCompacted;
        expect(compacted.wasReplaced, isTrue);
        expect(compacted.seq, 2);
        expect(reader.lastSeq, 2);
        expect(await reader.readChunk('k2'), _utf8('step-2'));
        expect(await reader.readChunk('k3'), isNull);
        expect(await reader.readChunk('k4'), isNull);

        // Corrupt truncation into the middle of the superblock still throws.
        final truncRaf = File(path).openSync(mode: FileMode.writeOnly);
        try {
          truncRaf
            ..writeFromSync(backupAtSeq2.sublist(0, 64))
            ..flushSync();
        } finally {
          truncRaf.closeSync();
        }
        await expectLater(
          reader.sync(),
          throwsA(isA<WalPackCorruptException>()),
        );
      },
    );

    test(
      '3c. in-place WAL branch divergence with identical Superblock AND '
      'identical file length triggers SyncCompacted(wasReplaced: true)',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_wal_diverge_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final pathA = '${dir.path}/branch.wpk';
        final pathB = '${dir.path}/branch_b.wpk';

        // Create identical compacted base snapshot.
        await _buildContainerFile(
          pathA,
          chunks: {'base': 'shared-base'},
          compactCount: 1,
        );
        File(pathA).copySync(pathB);

        // Branch A appends one frame of exact length L.
        final branchA = await WalPack.openFile(pathA);
        await branchA.putChunk(
          'delta',
          _utf8('branch-A-payload-0001'),
          codecId: codecIdNone,
        );

        // Branch B appends a different frame of the EXACT same length L on top
        // of the identical Superblock (same containerId, snapshotId, gen).
        final branchB = await WalPack.openFile(pathB);
        await branchB.putChunk(
          'delta',
          _utf8('branch-B-payload-9999'),
          codecId: codecIdNone,
        );
        await branchB.close();

        final bytesB = File(pathB).readAsBytesSync();
        expect(File(pathA).lengthSync(), bytesB.length);
        expect(
          await branchA.readChunk('delta'),
          _utf8('branch-A-payload-0001'),
        );

        // Overwrite pathA in place with Branch B bytes (same inode, same size,
        // same Superblock, different WAL payload).
        final raf = File(pathA).openSync(mode: FileMode.writeOnly);
        try {
          raf
            ..writeFromSync(bytesB)
            ..flushSync();
        } finally {
          raf.closeSync();
        }

        final res = await branchA.sync();
        expect(res, isA<SyncCompacted>());
        expect((res as SyncCompacted).wasReplaced, isTrue);
        expect(
          await branchA.readChunk('delta'),
          _utf8('branch-B-payload-9999'),
        );
        await branchA.close();
      },
    );

    test(
      '4. ENOENT window during watch(): writable handle never creates 0-byte '
      'file; ignoreMissing true waits cleanly, false emits error',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_enoent_watch_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/live.wpk';

        await _buildContainerFile(path, chunks: {'k': 'v1'}, compactCount: 1);

        final writable = await WalPack.openFile(path);
        final strictWatcher = await WalPack.openFile(path);
        addTearDown(() async {
          await writable.close();
          await strictWatcher.close();
        });

        final recovered = Completer<SyncCompacted>();
        final ignoredErrors = <Object>[];
        final sub1 = writable
            .watch(interval: const Duration(milliseconds: 25))
            .listen((event) {
              if (event is SyncCompacted && !recovered.isCompleted) {
                recovered.complete(event);
              }
            }, onError: ignoredErrors.add);
        addTearDown(sub1.cancel);

        final missingError = Completer<Object>();
        final sub2 = strictWatcher
            .watch(
              interval: const Duration(milliseconds: 25),
              ignoreMissing: false,
            )
            .listen(
              (_) {},
              onError: (Object err) {
                if (!missingError.isCompleted) {
                  missingError.complete(err);
                }
              },
            );
        addTearDown(sub2.cancel);

        // Delete the file and let multiple ticks run during the ENOENT window.
        File(path).deleteSync();
        final err = await missingError.future.timeout(
          const Duration(seconds: 5),
        );
        expect(err, isA<WalPackNotFoundException>());

        await Future<void>.delayed(const Duration(milliseconds: 100));
        // Writable handle MUST NOT have created a phantom 0-byte file!
        expect(File(path).existsSync(), isFalse);
        expect(ignoredErrors, isEmpty);

        // Explicit sync() during ENOENT throws WalPackNotFoundException without
        // creating a 0-byte file or poisoning the handle.
        await expectLater(
          writable.sync(),
          throwsA(isA<WalPackNotFoundException>()),
        );
        expect(File(path).existsSync(), isFalse);

        // Recreate container at path -> watcher immediately recovers.
        await _buildContainerFile(
          path,
          chunks: {'k': 'recreated-v2'},
          compactCount: 1,
        );
        final event = await recovered.future.timeout(
          const Duration(seconds: 5),
        );
        expect(event.wasReplaced, isTrue);
        expect(ignoredErrors, isEmpty);
        expect(await writable.readChunk('k'), _utf8('recreated-v2'));
      },
    );

    test(
      '5. concurrent WalPack.openFile(createIfMissing: true) vs reader '
      'sync()/openFile never observes a 0-byte uninitialized file',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_open_race_');
        addTearDown(() => dir.deleteSync(recursive: true));

        for (var i = 0; i < 20; i++) {
          final path = '${dir.path}/race_$i.wpk';
          final futures = <Future<WalPack>>[
            WalPack.openFile(path),
            WalPack.openFile(path),
            WalPack.openFile(path),
          ];
          final handles = await Future.wait(futures);
          expect(File(path).lengthSync(), greaterThanOrEqualTo(superblockSize));
          final cid = handles.first.containerId;
          expect(cid.isZero, isFalse);
          for (final h in handles) {
            expect(h.containerId, cid);
            await h.close();
          }
        }
      },
    );

    test(
      '6. commit(expectedSeq:) after external replacement with identical '
      'generation/lastSeq returns CommitConflict(wasReplaced: true), 0B write',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_commit_conflict_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/doc.wpk';
        final altPath = '${dir.path}/alt.wpk';

        await _buildContainerFile(
          path,
          chunks: {'k': 'old-data'},
          compactCount: 1,
        );
        await _buildContainerFile(
          altPath,
          chunks: {'k': 'replaced-data'},
          compactCount: 1,
        );

        final pack = await WalPack.openFile(path);
        addTearDown(pack.close);
        expect(pack.generation, 2);
        expect(pack.lastSeq, 1);

        // Replace file with identical generation (2) and lastSeq (1).
        File(altPath).renameSync(path);
        final lengthBefore = File(path).lengthSync();

        final result = await pack.commit(
          (tx) => tx.putChunk('extra', _utf8('should-not-write')),
          expectedSeq: 1,
        );
        expect(result, isA<CommitConflict>());
        final conflict = result as CommitConflict;
        expect(conflict.wasCompacted, isTrue);
        expect(conflict.wasReplaced, isTrue);
        expect(conflict.expectedSeq, 1);
        expect(conflict.actualSeq, 1);
        // Zero bytes written to the new file.
        expect(File(path).lengthSync(), lengthBefore);
        expect(await pack.readChunk('extra'), isNull);
        expect(await pack.readChunk('k'), _utf8('replaced-data'));
      },
    );

    test(
      '7. commit() when file is deleted throws WalPackNotFoundException and '
      'close() succeeds cleanly even with unflushed writes',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_commit_missing_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/doc.wpk';

        final pack = await WalPack.openFile(
          path,
          options: const WalPackOptions(flushOnCommit: false),
        );
        await pack.putChunk('k1', _utf8('unflushed-data'));
        File(path).deleteSync();

        await expectLater(
          pack.putChunk('k2', _utf8('lost-write')),
          throwsA(isA<WalPackNotFoundException>()),
        );
        expect(File(path).existsSync(), isFalse);

        // Must close cleanly without throwing on pending flush.
        await pack.close();
        expect(pack.isClosed, isTrue);
        expect(File(path).existsSync(), isFalse);
      },
    );

    test(
      '8. compact(expectedSeq:, expectedContainerId:) throws '
      'WalPackConflictException when a peer appends or replaces before lock',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_compact_occ_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/doc.wpk';

        final a = await WalPack.openFile(path);
        final b = await WalPack.openFile(path);
        addTearDown(() async {
          await a.close();
          await b.close();
        });

        await a.putChunk('k1', _utf8('v1'));
        await b.sync();
        final expectedSeq = a.lastSeq;
        final expectedCid = a.containerId;

        // Peer appends a frame before `a.compact(...)`.
        await b.putChunk('k2', _utf8('v2'));
        await expectLater(
          a.compact(expectedSeq: expectedSeq, expectedContainerId: expectedCid),
          throwsA(isA<WalPackConflictException>()),
        );

        // Now external replacement changes containerId while keeping lastSeq.
        final altPath = '${dir.path}/alt.wpk';
        await _buildContainerFile(altPath, chunks: {'x': '1', 'y': '2'});
        File(altPath).renameSync(path);
        expect(a.lastSeq, 2);

        await expectLater(
          a.compact(expectedSeq: 2, expectedContainerId: expectedCid),
          throwsA(isA<WalPackConflictException>()),
        );
      },
    );

    test(
      '9a. transient IoStorageBackend(keepHandleOpen: false) revalidates '
      'readChunk/readChunks across replacement with identical generation and lastSeq',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_transient_io_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/doc.wpk';
        final altPath = '${dir.path}/alt.wpk';

        await _buildContainerFile(
          path,
          chunks: {'p/1': 'old-one', 'p/2': 'old-two'},
          compactCount: 1,
        );
        await _buildContainerFile(
          altPath,
          chunks: {'p/1': 'brand-new-one-longer', 'p/2': 'brand-new-two'},
          compactCount: 1,
        );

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
        addTearDown(reader.close);

        // Warm cache for p/1 only.
        expect(await reader.readChunk('p/1'), _utf8('old-one'));
        expect(reader.generation, 2);
        expect(reader.lastSeq, 2);

        // Replace path with altPath (gen=2, lastSeq=2, no .lock edit).
        File(altPath).renameSync(path);

        final batch = await reader.readChunks(['p/1', 'p/2']);
        expect(batch['p/1'], _utf8('brand-new-one-longer'));
        expect(batch['p/2'], _utf8('brand-new-two'));
      },
    );

    test(
      '9b. SharedMemoryStorage revalidates readChunk/readChunks and commitWithRetry '
      'across replacement with identical generation and lastSeq',
      () async {
        final storage = SharedMemoryStorage();
        final writer = await WalPack.open(
          backend: storage.openBackend(),
          options: WalPackOptions(lockStrategy: storage.openLock()),
        );
        await writer.putChunk('k/1', _utf8('mem-old-1'));
        await writer.putChunk('k/2', _utf8('mem-old-2'));
        await writer.compact();

        final reader = await WalPack.open(
          backend: storage.openBackend(),
          options: WalPackOptions(
            readCacheBytes: 1 << 20,
            lockStrategy: storage.openLock(),
          ),
        );
        addTearDown(() async {
          await writer.close();
          await reader.close();
        });

        expect(await reader.readChunk('k/1'), _utf8('mem-old-1'));
        expect(reader.generation, 2);
        expect(reader.lastSeq, 2);

        // Build an independent in-memory container with the exact same
        // generation (2) and lastSeq (2), then swap the shared memory buffer.
        final fresh = await WalPack.inMemory();
        await fresh.putChunk('k/1', _utf8('mem-new-1-longer'));
        await fresh.putChunk('k/2', _utf8('mem-new-2'));
        await fresh.compact();
        final freshBytes = await fresh.exportBytes();
        await fresh.close();

        final rawBackend = storage.openBackend();
        await rawBackend.atomicReplace((temp) async {
          await temp.writeSegmentsAt(0, [freshBytes]);
        });
        await rawBackend.close();

        // readChunks must detect epoch bump and serve only new snapshot data.
        final batch = await reader.readChunks(['k/1', 'k/2']);
        expect(batch['k/1'], _utf8('mem-new-1-longer'));
        expect(batch['k/2'], _utf8('mem-new-2'));
      },
    );

    test(
      '10. formatVersion=2 compatibility: 0.3.0 zero-ID containers open and '
      'get identity on compact, half-zero ID throws Corrupt, and short .lock '
      'heals to 32B',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_fmt_v2_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/legacy030.wpk';

        expect(walPackFormatVersion, 2);

        // Half-zero identity is rejected as corrupt.
        const halfZeroSb = Superblock(
          formatVersion: walPackFormatVersion,
          appId: 'AMBR',
          generation: 1,
          tocOffset: superblockSize,
          tocLength: 0,
          tocCrc32: 0,
          walStartOffset: superblockSize,
          baseSeq: 0,
          entryCount: 0,
          containerId: WalPackId(1, 2),
        );
        expect(
          () => decodeSuperblock(encodeSuperblock(halfZeroSb)),
          throwsA(isA<WalPackCorruptException>()),
        );

        // 0.3.0 container (version=2, compatFlags=0, bytes 68..124 zero) +
        // 16-byte .lock opens cleanly and heals .lock to 32 bytes.
        const legacy030Sb = Superblock(
          formatVersion: walPackFormatVersion,
          appId: 'AMBR',
          generation: 1,
          tocOffset: superblockSize,
          tocLength: 0,
          tocCrc32: 0,
          walStartOffset: superblockSize,
          baseSeq: 0,
          entryCount: 0,
        );
        final legacyBytes = encodeSuperblock(legacy030Sb);
        expect(ByteData.sublistView(legacyBytes).getUint16(4, .little), 2);
        expect(ByteData.sublistView(legacyBytes).getUint16(6, .little), 0);
        File(path).writeAsBytesSync(legacyBytes);
        File('$path.lock').writeAsBytesSync(Uint8List(16));

        final rw = await WalPack.openFile(
          path,
          options: const WalPackOptions(expectedAppId: 'AMBR'),
        );
        expect(rw.containerId, WalPackId.zero);
        expect(rw.snapshotId, WalPackId.zero);
        expect(File('$path.lock').lengthSync(), 32);

        await rw.putChunk('k', _utf8('hello-040'));
        await rw.compact();
        final assignedCid = rw.containerId;
        final assignedSid = rw.snapshotId;
        expect(assignedCid.isZero, isFalse);
        expect(assignedSid.isZero, isFalse);

        // New 0.4.0 container keeps formatVersion == 2 and compatFlags == 0.
        final diskRaw = File(path).readAsBytesSync();
        expect(ByteData.sublistView(diskRaw).getUint16(4, .little), 2);
        expect(ByteData.sublistView(diskRaw).getUint16(6, .little), 0);

        // Second compaction preserves containerId and rotates snapshotId.
        await rw.putChunk('k2', _utf8('world'));
        await rw.compact();
        expect(rw.containerId, assignedCid);
        expect(rw.snapshotId, isNot(assignedSid));

        // Unknown future compatFlag bit with non-zero bytes 84..123 is
        // tolerated while preserving containerId/snapshotId.
        final futureRaw = Uint8List.fromList(
          diskRaw.sublist(0, superblockSize),
        );
        ByteData.sublistView(futureRaw).setUint16(6, 1 << 6, .little);
        futureRaw[100] = 0xAB;
        final decodedFuture = decodeSuperblock(_resealSuperblock(futureRaw));
        expect(decodedFuture.containerId, assignedCid);
        expect(decodedFuture.snapshotId, assignedSid);
        expect(decodedFuture.compatFlags, 1 << 6);

        await rw.close();
      },
    );

    test(
      '11. symlink retargeting triggers SyncCompacted(wasReplaced: true), '
      'rebinds lock file without split-brain, and ignores temp files in watch',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_symlink_watch_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final v1Path = '${dir.path}/v1.wpk';
        final v2Path = '${dir.path}/v2.wpk';
        final linkPath = '${dir.path}/current.wpk';

        await _buildContainerFile(
          v1Path,
          chunks: {'v': 'one'},
          compactCount: 1,
        );
        await _buildContainerFile(
          v2Path,
          chunks: {'v': 'two'},
          compactCount: 1,
        );
        Link(linkPath).createSync(v1Path);

        final pack = await WalPack.openFile(linkPath);
        addTearDown(pack.close);
        expect(await pack.readChunk('v'), _utf8('one'));

        final replaced = Completer<SyncCompacted>();
        final errors = <Object>[];
        final sub = pack
            .watch(interval: const Duration(milliseconds: 50))
            .listen((event) {
              if (event is SyncCompacted && !replaced.isCompleted) {
                replaced.complete(event);
              }
            }, onError: errors.add);
        addTearDown(sub.cancel);

        // Write a sibling temp file that must be ignored by basename filter.
        final tmpFile = File('$linkPath.compact.99999.0.tmp')
          ..writeAsBytesSync([1, 2, 3]);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        tmpFile.deleteSync();
        expect(errors, isEmpty);

        // Retarget symlink atomically via temp symlink rename.
        final tempLink = '${dir.path}/current.wpk.next';
        Link(tempLink).createSync(v2Path);
        Link(tempLink).renameSync(linkPath);

        final event = await replaced.future.timeout(const Duration(seconds: 5));
        expect(event.wasReplaced, isTrue);
        expect(await pack.readChunk('v'), _utf8('two'));
        expect(errors, isEmpty);

        // Verify lock rebinding (no split-brain): a new handle opened directly
        // on v2Path coordinates through the exact same v2.wpk.lock as `pack`.
        final directPeer = await WalPack.openFile(v2Path);
        addTearDown(directPeer.close);

        await pack.putChunk('after_retarget', _utf8('synced'));
        await pack.compact();
        final v2Lock = AdjacentLockStrategy(v2Path, readOnly: true);
        addTearDown(v2Lock.close);
        final v2LockState = await v2Lock.withSharedLock(
          () async => v2Lock.readSnapshotStateSync(),
        );
        expect(v2LockState.committed, pack.generation);
        expect(v2LockState.containerId, pack.containerId);
        expect(v2LockState.snapshotId, pack.snapshotId);

        final peerSync = await directPeer.sync();
        expect(peerSync, isA<SyncCompacted>());
        expect((peerSync as SyncCompacted).wasReplaced, isFalse);
        expect(await directPeer.readChunk('after_retarget'), _utf8('synced'));

        // Same check for TempDirLockStrategy.
        final lockDir = '${dir.path}/locks';
        final link2 = '${dir.path}/temp_link.wpk';
        Link(link2).createSync(v1Path);
        final tempPack = await WalPack.openFile(
          link2,
          options: WalPackOptions(
            lockStrategy: TempDirLockStrategy(link2, lockDirectory: lockDir),
          ),
        );
        addTearDown(tempPack.close);
        final tmpLink2 = '${dir.path}/temp_link.wpk.next';
        Link(tmpLink2).createSync(v2Path);
        Link(tmpLink2).renameSync(link2);
        expect(await tempPack.sync(), isA<SyncCompacted>());
        await tempPack.putChunk('via_temp_lock', _utf8('ok'));
        await tempPack.compact();

        final v2TempLock = TempDirLockStrategy(
          v2Path,
          lockDirectory: lockDir,
          readOnly: true,
        );
        addTearDown(v2TempLock.close);
        final v2TempState = await v2TempLock.withSharedLock(
          () async => v2TempLock.readSnapshotStateSync(),
        );
        expect(v2TempState.committed, tempPack.generation);
        expect(v2TempState.snapshotId, tempPack.snapshotId);
      },
      testOn: 'linux || mac-os',
    );

    test(
      '12. POSIX reads after ENOENT or mid-cp failure respect '
      '_pendingFullReload without serving stale cache or old offsets',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_pending_read_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/live.wpk';
        final altPath = '${dir.path}/alt.wpk';

        final initial = await _buildContainerFile(
          path,
          chunks: {'page/1': 'old-cached-value', 'extra': 'old-extra'},
          compactCount: 1,
        );
        await _buildContainerFile(
          altPath,
          chunks: {
            'page/1': 'brand-new-value-after-enoent-with-different-offset',
            'page/2': 'added-page-2',
          },
          compactCount: 1,
        );

        final pack = await WalPack.openFile(
          path,
          options: const WalPackOptions(readCacheBytes: 1 << 20),
        );
        addTearDown(pack.close);
        expect(await pack.readChunk('page/1'), _utf8('old-cached-value'));
        expect(pack.containerId, initial.containerId);

        // Case A: ENOENT sets _pendingFullReload = true and closes _raf.
        File(path).deleteSync();
        await expectLater(
          pack.sync(),
          throwsA(isA<WalPackNotFoundException>()),
        );

        // Replacement appears; call readChunk directly BEFORE sync!
        File(altPath).renameSync(path);
        expect(
          await pack.readChunk('page/1'),
          _utf8('brand-new-value-after-enoent-with-different-offset'),
        );
        expect(await pack.readChunk('page/2'), _utf8('added-page-2'));
        expect(await pack.readChunk('extra'), isNull);

        // Case B: Mid-cp truncated file causes sync() to fail AFTER reopen(),
        // leaving _pendingFullReload = true; once valid bytes finish copying,
        // readChunks/readChunkRaw/readOps must reload cleanly before reading.
        final alt2Path = '${dir.path}/alt2.wpk';
        final builder2 = await WalPack.openFile(alt2Path);
        await builder2.putChunk('page/1', _utf8('after-mid-cp-v3'));
        await builder2.appendOp(opType: 7, payload: _utf8('op-v3'));
        await builder2.close();
        final alt2Bytes = File(alt2Path).readAsBytesSync();

        File(path).writeAsBytesSync(alt2Bytes.sublist(0, 40));
        await expectLater(
          pack.sync(),
          throwsA(isA<WalPackCorruptException>()),
        );

        File(path).writeAsBytesSync(alt2Bytes);
        final batch = await pack.readChunks(['page/1']);
        expect(batch['page/1'], _utf8('after-mid-cp-v3'));
        final ops = await pack.readOps();
        expect(ops.single.payload, _utf8('op-v3'));
        final raw = await pack.readChunkRaw('page/1');
        expect(raw, isNotNull);
      },
    );

    test(
      '13. stale TempDirLockStrategy .lock after external mv does NOT cause '
      'repeated reopen() on idle sync ticks, and compact() heals .lock',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_stale_lock_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final lockDir = '${dir.path}/locks';
        final path = '${dir.path}/doc.wpk';
        final altPath = '${dir.path}/alt.wpk';

        await _buildContainerFile(path, chunks: {'k': 'v1'}, compactCount: 1);
        await _buildContainerFile(
          altPath,
          chunks: {'k': 'v2'},
          compactCount: 1,
        );

        final innerBackend = await IoStorageBackend.open(
          path,
          createIfMissing: false,
          readOnly: false,
        );
        final countingBackend = _ReopenCountingBackend(innerBackend);
        final lockStrategy = TempDirLockStrategy(path, lockDirectory: lockDir);

        final pack = await WalPack.open(
          backend: countingBackend,
          options: WalPackOptions(
            readCacheBytes: 1 << 20,
            lockStrategy: lockStrategy,
          ),
        );
        addTearDown(pack.close);
        expect(await pack.readChunk('k'), _utf8('v1'));

        // External `mv alt.wpk doc.wpk` leaves TempDirLockStrategy .lock stale!
        File(altPath).renameSync(path);

        final firstSync = await pack.sync();
        expect(firstSync, isA<SyncCompacted>());
        expect((firstSync as SyncCompacted).wasReplaced, isTrue);
        expect(await pack.readChunk('k'), _utf8('v2'));

        // Cached reads on ALL platforms (including transient Windows handles)
        // must not reopen or re-read disk while `.lock` and path are unchanged.
        final reopensBeforeReads = countingBackend.reopenCount;
        final readsBeforeReads = countingBackend.readCount;
        for (var i = 0; i < 5; i++) {
          expect(await pack.readChunk('k'), _utf8('v2'));
        }
        expect(countingBackend.reopenCount, reopensBeforeReads);
        expect(countingBackend.readCount, readsBeforeReads);

        // Subsequent idle sync ticks MUST NOT reopen the backend repeatedly!
        // On POSIX (`keepHandleOpen: true`), idle sync also performs zero
        // reads; on Windows (`keepHandleOpen: false`, `FileStat` without
        // inodes), each explicit sync verifies the 128-byte Superblock once.
        final reopensAfterSync = countingBackend.reopenCount;
        final readsAfterSync = countingBackend.readCount;
        for (var i = 0; i < 5; i++) {
          expect(await pack.sync(), isA<SyncUpToDate>());
        }
        expect(countingBackend.reopenCount, reopensAfterSync);
        expect(
          countingBackend.readCount,
          Platform.isWindows ? readsAfterSync + 5 : readsAfterSync,
        );

        // Calling compact() heals the stale .lock to the new containerId/gen.
        await pack.compact();
        final lockState = await lockStrategy.withSharedLock(
          () async => lockStrategy.readSnapshotStateSync(),
        );
        expect(lockState.committed, pack.generation);
        expect(lockState.pending, pack.generation);
        expect(lockState.containerId, pack.containerId);
        expect(lockState.snapshotId, pack.snapshotId);
      },
    );

    test(
      '14. flush() with flushOnCommit: false fails honestly on deleted or '
      'externally replaced file instead of fsyncing unlinked inode',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_flush_guard_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final pathA = '${dir.path}/a.wpk';
        final pathB = '${dir.path}/b.wpk';
        final altPath = '${dir.path}/alt.wpk';

        // Case A: deleted before flush() -> WalPackNotFoundException + close.
        final packA = await WalPack.openFile(
          pathA,
          options: const WalPackOptions(flushOnCommit: false),
        );
        await packA.putChunk('k1', _utf8('unflushed'));
        File(pathA).deleteSync();
        await expectLater(
          packA.flush(),
          throwsA(isA<WalPackNotFoundException>()),
        );
        expect(File(pathA).existsSync(), isFalse);
        await packA.close();

        // Case B: replaced via mv before flush() -> WalPackConflictException +
        // reloads replacement container.
        await _buildContainerFile(
          altPath,
          chunks: {'k1': 'from-alt'},
          compactCount: 1,
        );
        final packB = await WalPack.openFile(
          pathB,
          options: const WalPackOptions(flushOnCommit: false),
        );
        addTearDown(packB.close);
        await packB.putChunk('k1', _utf8('unflushed-b'));
        File(altPath).renameSync(pathB);

        await expectLater(
          packB.flush(),
          throwsA(isA<WalPackConflictException>()),
        );
        expect(await packB.readChunk('k1'), _utf8('from-alt'));
      },
    );

    test(
      '15. sameInodeModified preserves _pendingFullReload when partial '
      'in-place cp exceeds old walEndOffset, and peer WAL appends '
      'acknowledge baseline without repeated idle reads',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_same_inode_ack_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/live.wpk';
        final bigPath = '${dir.path}/big.wpk';

        // Case A: small initial file overwritten in-place by a larger container
        // whose partial copy is ALREADY >= old walEndOffset (so `fileLength <
        // walEndOffset` does NOT trigger), then completed before `readChunk()`.
        await _buildContainerFile(
          path,
          chunks: {'k': 'small'},
          compactCount: 1,
        );
        final smallSize = File(path).lengthSync();

        final bigRng = Random(12345);
        final incompressiblePad = String.fromCharCodes(
          List<int>.generate(2048, (_) => 33 + bigRng.nextInt(90)),
        );
        await _buildContainerFile(
          bigPath,
          chunks: {
            'k': 'brand-new-payload-after-large-partial-cp',
            'pad': incompressiblePad,
          },
          compactCount: 1,
        );
        final bigBytes = File(bigPath).readAsBytesSync();
        expect(bigBytes.length, greaterThan(smallSize + 1024));

        final posixPack = await WalPack.openFile(
          path,
          options: const WalPackOptions(readCacheBytes: 1 << 20),
        );
        addTearDown(posixPack.close);
        expect(await posixPack.readChunk('k'), _utf8('small'));

        // Partial in-place write longer than old walEndOffset, shorter than
        // big container's walStartOffset -> sync() fails on sameInodeModified.
        final partialLen = smallSize + 256;
        final raf1 = File(path).openSync(mode: FileMode.writeOnly);
        try {
          raf1
            ..writeFromSync(bigBytes, 0, partialLen)
            ..flushSync();
        } finally {
          raf1.closeSync();
        }
        await expectLater(
          posixPack.sync(),
          throwsA(isA<WalPackCorruptException>()),
        );

        // Finish writing full bytes in-place; direct readChunk() on POSIX must
        // revalidate via _pendingFullReload instead of serving stale cache.
        final raf2 = File(path).openSync(mode: FileMode.writeOnly);
        try {
          raf2
            ..writeFromSync(bigBytes)
            ..flushSync();
        } finally {
          raf2.closeSync();
        }
        expect(
          await posixPack.readChunk('k'),
          _utf8('brand-new-payload-after-large-partial-cp'),
        );

        // Case B: peer WAL append updates path baseline so idle sync() ticks
        // and transient cached readChunk() calls do zero extra backend reads.
        final peer = await WalPack.openFile(path);
        addTearDown(peer.close);

        final idleBackend = _ReopenCountingBackend(
          await IoStorageBackend.open(
            path,
            createIfMissing: false,
            readOnly: true,
            keepHandleOpen: true,
          ),
        );
        final idleReader = await WalPack.open(
          backend: idleBackend,
          options: WalPackOptions(
            readOnly: true,
            lockStrategy: AdjacentLockStrategy(path, readOnly: true),
          ),
        );
        addTearDown(idleReader.close);

        final transientBackend = _ReopenCountingBackend(
          await IoStorageBackend.open(
            path,
            createIfMissing: false,
            readOnly: true,
            keepHandleOpen: false,
          ),
        );
        final transientReader = await WalPack.open(
          backend: transientBackend,
          options: WalPackOptions(
            readOnly: true,
            readCacheBytes: 1 << 20,
            lockStrategy: AdjacentLockStrategy(path, readOnly: true),
          ),
        );
        addTearDown(transientReader.close);

        await peer.putChunk('peer_key', _utf8('peer-value'));
        expect(await idleReader.sync(), isA<SyncAppended>());
        final readsAfterPeerSync = idleBackend.readCount;
        for (var i = 0; i < 5; i++) {
          expect(await idleReader.sync(), isA<SyncUpToDate>());
        }
        expect(idleBackend.readCount, readsAfterPeerSync);

        // First transient read syncs & caches; subsequent cached reads do zero
        // disk reads because checkPathIdentity() returns `.unchanged`.
        expect(
          await transientReader.readChunk('peer_key'),
          _utf8('peer-value'),
        );
        final transientReadsAfterWarm = transientBackend.readCount;
        for (var i = 0; i < 5; i++) {
          expect(
            await transientReader.readChunk('peer_key'),
            _utf8('peer-value'),
          );
        }
        expect(transientBackend.readCount, transientReadsAfterWarm);
      },
    );

    test(
      '16. flush() with flushOnCommit: false succeeds cleanly when a '
      'cooperating peer compacted our committed write',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_flush_compact_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/shared.wpk';

        final handleA = await WalPack.openFile(
          path,
          options: const WalPackOptions(flushOnCommit: false),
        );
        final handleB = await WalPack.openFile(path);
        addTearDown(() async {
          await handleA.close();
          await handleB.close();
        });

        await handleA.putChunk('k1', _utf8('written-by-a'));
        expect(handleA.lastSeq, 1);

        // Cooperating peer compacts (incorporating k1 and fsyncing new inode).
        await handleB.compact();
        expect(handleB.generation, 2);
        expect(await handleB.readChunk('k1'), _utf8('written-by-a'));

        // handleA.flush() must NOT throw WalPackConflictException.
        await handleA.flush();
        expect(handleA.generation, 2);
        expect(handleA.lastSeq, 1);
        expect(await handleA.readChunk('k1'), _utf8('written-by-a'));
      },
    );

    test(
      '17. first cooperating compact() on a 0.3.0 zero-ID container yields '
      'wasReplaced: false, while external mv still yields wasReplaced: true',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_030_upgrade_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final coopPath = '${dir.path}/coop030.wpk';
        final mvPath = '${dir.path}/mv030.wpk';
        final foreignPath = '${dir.path}/foreign040.wpk';

        const legacy030Sb = Superblock(
          formatVersion: walPackFormatVersion,
          appId: 'AMBR',
          generation: 1,
          tocOffset: superblockSize,
          tocLength: 0,
          tocCrc32: 0,
          walStartOffset: superblockSize,
          baseSeq: 0,
          entryCount: 0,
        );
        final legacyBytes = encodeSuperblock(legacy030Sb);
        File(coopPath).writeAsBytesSync(legacyBytes);
        File(mvPath).writeAsBytesSync(legacyBytes);

        // Case A: cooperating peer upgrades 0.3.0 zero-ID container via
        // compact.
        final peerA = await WalPack.openFile(
          coopPath,
          options: const WalPackOptions(expectedAppId: 'AMBR'),
        );
        final peerB = await WalPack.openFile(
          coopPath,
          options: const WalPackOptions(expectedAppId: 'AMBR'),
        );
        addTearDown(() async {
          await peerA.close();
          await peerB.close();
        });
        expect(peerA.containerId, WalPackId.zero);

        await peerB.putChunk('k', _utf8('upgraded'));
        await peerB.compact();
        expect(peerB.containerId.isZero, isFalse);

        final coopSync = await peerA.sync();
        expect(coopSync, isA<SyncCompacted>());
        expect((coopSync as SyncCompacted).wasReplaced, isFalse);
        expect(peerA.containerId, peerB.containerId);
        expect(peerA.snapshotId, peerB.snapshotId);
        expect(await peerA.readChunk('k'), _utf8('upgraded'));

        // Case B: external `mv` of a foreign 0.4.0 container over a 0.3.0 file
        // still reports wasReplaced: true.
        await _buildContainerFile(
          foreignPath,
          chunks: {'k': 'foreign'},
          compactCount: 1,
          appId: 'AMBR',
        );
        final mvHandle = await WalPack.openFile(
          mvPath,
          options: const WalPackOptions(expectedAppId: 'AMBR'),
        );
        addTearDown(mvHandle.close);
        File(foreignPath).renameSync(mvPath);

        final mvSync = await mvHandle.sync();
        expect(mvSync, isA<SyncCompacted>());
        expect((mvSync as SyncCompacted).wasReplaced, isTrue);
        expect(await mvHandle.readChunk('k'), _utf8('foreign'));
      },
    );

    test(
      '18. ancestor directory symlink retarget rebinds locks without '
      'split-brain and dangling symlink retarget wakes watch on target '
      'creation',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_sym_edge_');
        addTearDown(() => dir.deleteSync(recursive: true));

        // Case A: ancestor directory symlink (/releases/current/doc.wpk).
        final v1Dir = Directory('${dir.path}/releases/v1')
          ..createSync(recursive: true);
        final v2Dir = Directory('${dir.path}/releases/v2')
          ..createSync(recursive: true);
        final v1Doc = '${v1Dir.path}/doc.wpk';
        final v2Doc = '${v2Dir.path}/doc.wpk';
        await _buildContainerFile(v1Doc, chunks: {'v': '1'}, compactCount: 1);
        await _buildContainerFile(v2Doc, chunks: {'v': '2'}, compactCount: 1);

        final currentDirLink = '${dir.path}/releases/current';
        Link(currentDirLink).createSync(v1Dir.path);
        final logicalPath = '$currentDirLink/doc.wpk';

        final adjPack = await WalPack.openFile(logicalPath);
        final lockDir = '${dir.path}/temp_locks';
        final tempPack = await WalPack.openFile(
          logicalPath,
          options: WalPackOptions(
            lockStrategy: TempDirLockStrategy(
              logicalPath,
              lockDirectory: lockDir,
            ),
          ),
        );
        addTearDown(() async {
          await adjPack.close();
          await tempPack.close();
        });
        expect(await adjPack.readChunk('v'), _utf8('1'));

        // Switch ancestor symlink releases/current -> v2 atomically.
        final nextDirLink = '${dir.path}/releases/current.next';
        Link(nextDirLink).createSync(v2Dir.path);
        Link(nextDirLink).renameSync(currentDirLink);

        expect(await adjPack.sync(), isA<SyncCompacted>());
        expect(await adjPack.readChunk('v'), _utf8('2'));
        await adjPack.putChunk('after_dir_switch', _utf8('ok'));
        await adjPack.compact();

        final directV2Adj = AdjacentLockStrategy(v2Doc, readOnly: true);
        addTearDown(directV2Adj.close);
        final adjLockState = await directV2Adj.withSharedLock(
          () async => directV2Adj.readSnapshotStateSync(),
        );
        expect(adjLockState.committed, adjPack.generation);
        expect(adjLockState.snapshotId, adjPack.snapshotId);

        expect(await tempPack.sync(), isA<SyncCompacted>());
        await tempPack.putChunk('after_dir_switch_tmp', _utf8('ok2'));
        await tempPack.compact();
        final directV2Temp = TempDirLockStrategy(
          v2Doc,
          lockDirectory: lockDir,
          readOnly: true,
        );
        addTearDown(directV2Temp.close);
        final tempLockState = await directV2Temp.withSharedLock(
          () async => directV2Temp.readSnapshotStateSync(),
        );
        expect(tempLockState.committed, tempPack.generation);
        expect(tempLockState.snapshotId, tempPack.snapshotId);

        // Case B: dangling symlink retarget to /dirB/v2.wpk BEFORE v2.wpk
        // exists still binds target directory watcher so creating v2.wpk wakes
        // watch() immediately without waiting for the 30s fallback interval.
        final dirA = Directory('${dir.path}/dirA')..createSync();
        final dirB = Directory('${dir.path}/dirB')..createSync();
        final targetV1 = '${dirB.path}/v1.wpk';
        final targetV2 = '${dirB.path}/v2.wpk';
        final linkInA = '${dirA.path}/current.wpk';
        await _buildContainerFile(
          targetV1,
          chunks: {'d': 'initial'},
          compactCount: 1,
        );
        Link(linkInA).createSync(targetV1);

        final watchPack = await WalPack.openFile(linkInA);
        addTearDown(watchPack.close);
        final woke = Completer<SyncCompacted>();
        final watchSub = watchPack
            .watch(interval: const Duration(seconds: 30))
            .listen((event) {
              if (event is SyncCompacted && !woke.isCompleted) {
                woke.complete(event);
              }
            });
        addTearDown(watchSub.cancel);

        // Retarget symlink to not-yet-existing dirB/v2.wpk (dangling).
        final nextLink = '${dirA.path}/current.wpk.next';
        Link(nextLink).createSync(targetV2);
        Link(nextLink).renameSync(linkInA);
        await Future<void>.delayed(const Duration(milliseconds: 80));

        // Now create dirB/v2.wpk: OS watch on dirB must fire immediately.
        await _buildContainerFile(
          targetV2,
          chunks: {'d': 'created-later'},
          compactCount: 1,
        );
        final ev = await woke.future.timeout(const Duration(seconds: 5));
        expect(ev.wasReplaced, isTrue);
        expect(await watchPack.readChunk('d'), _utf8('created-later'));
      },
      testOn: 'linux || mac-os',
    );

    test(
      '19. NoLockStrategy on file backend still syncs external replacements '
      'in exportBytes/copyTo, verifyIntegrity, and commitWithRetry',
      () async {
        final dir = Directory.systemTemp.createTempSync('wpk_nolock_sync_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = '${dir.path}/doc.wpk';
        final altPath = '${dir.path}/alt.wpk';

        await _buildContainerFile(path, chunks: {'k': 'v1'}, compactCount: 1);
        await _buildContainerFile(
          altPath,
          chunks: {'k': 'replaced-v2'},
          compactCount: 1,
        );

        final pack = await WalPack.openFile(
          path,
          options: const WalPackOptions(lockStrategy: NoLockStrategy()),
        );
        addTearDown(pack.close);
        expect(await pack.readChunk('k'), _utf8('v1'));

        // External `mv` replacement.
        File(altPath).renameSync(path);

        // exportBytes / copyTo must copy the NEW file, not old unlinked inode.
        final exported = await pack.exportBytes();
        final restored = await WalPack.inMemory(initialBytes: exported);
        addTearDown(restored.close);
        expect(await restored.readChunk('k'), _utf8('replaced-v2'));

        // Replace again and verify verifyIntegrity() & commitWithRetry(max: 1).
        final alt2Path = '${dir.path}/alt2.wpk';
        await _buildContainerFile(
          alt2Path,
          chunks: {'k': 'replaced-v3'},
          compactCount: 1,
        );
        File(alt2Path).renameSync(path);

        final verification = await pack.verifyIntegrity();
        expect(verification.isValid, isTrue);
        expect(await pack.readChunk('k'), _utf8('replaced-v3'));

        final alt3Path = '${dir.path}/alt3.wpk';
        await _buildContainerFile(
          alt3Path,
          chunks: {'k': 'replaced-v4'},
          compactCount: 1,
        );
        File(alt3Path).renameSync(path);

        final commitRes = await pack.commitWithRetry(
          () async => (await pack.readChunk('k'))!,
          (tx, current) => tx.putChunk('seen', current),
          maxAttempts: 1,
        );
        expect(commitRes, isA<CommitCommitted>());
        expect(await pack.readChunk('seen'), _utf8('replaced-v4'));
      },
    );
  });
}

final class _ReopenCountingBackend
    implements
        PathIdentityStorageBackend,
        TransientHandleStorageBackend,
        FastCopyStorageBackend,
        AtomicSwapLifecycleBackend,
        QuarantineStorageBackend {
  _ReopenCountingBackend(this.inner);

  final IoStorageBackend inner;
  var reopenCount = 0;
  var readCount = 0;

  @override
  bool get reopensOnEachAccess => inner.reopensOnEachAccess;

  @override
  Future<PathIdentityStatus> checkPathIdentity() => inner.checkPathIdentity();

  @override
  Future<void> acknowledgePathIdentity() => inner.acknowledgePathIdentity();

  @override
  Future<int> length() => inner.length();

  @override
  Future<Uint8List> readAt(int offset, int length) {
    readCount++;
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
  Future<void> atomicReplaceWithHooks(
    Future<void> Function(StorageBackend temp) buildTemp, {
    void Function()? onBeforeSwap,
    void Function()? onAfterSwap,
  }) => inner.atomicReplaceWithHooks(
    buildTemp,
    onBeforeSwap: onBeforeSwap,
    onAfterSwap: onAfterSwap,
  );

  @override
  Future<void> copyRangeTo({
    required int sourceOffset,
    required int length,
    required StorageBackend dest,
    required int destOffset,
  }) => inner.copyRangeTo(
    sourceOffset: sourceOffset,
    length: length,
    dest: dest,
    destOffset: destOffset,
  );

  @override
  Future<String?> quarantineTornTail({
    required int offset,
    required int length,
    required int seq,
  }) => inner.quarantineTornTail(offset: offset, length: length, seq: seq);

  @override
  Future<void> reopen() {
    reopenCount++;
    return inner.reopen();
  }

  @override
  Future<void> close() => inner.close();
}

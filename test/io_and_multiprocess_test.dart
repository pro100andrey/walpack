import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/walpack.dart';
import 'package:walpack/walpack_io.dart';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  group('Native File I/O & Multi-Process Concurrency', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('walpack_test_');
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test(
      'lazy cold open, live sync across handles, and concurrent async commits',
      () async {
        final filePath = '${tempDir.path}/project.wpk';
        final handleA = await WalPack.openFile(
          filePath,
          options: const WalPackOptions(appId: 'PICO'),
        );

        // Write several blobs including large payloads
        final bigBlob = Uint8List.fromList(
          List<int>.generate(256 * 1024, (i) => (i * 17) & 0xFF),
        );
        await handleA.putChunk('blob/big', bigBlob, codecId: codecIdNone);
        await handleA.putChunk('meta/info', _utf8('v1'));

        // Only the container and its adjacent default lock file exist.
        expect(
          tempDir.listSync().map((e) => e.uri.pathSegments.last).toSet(),
          {'project.wpk', 'project.wpk.lock'},
        );

        // Second handle in same process syncs live WAL updates and compactions
        final handleB = await WalPack.openFile(
          filePath,
          options: const WalPackOptions(expectedAppId: 'PICO'),
        );
        expect(handleB.lastSeq, 2);

        await handleA.putChunk('meta/info', _utf8('v2'));
        final syncRes = await handleB.sync();
        expect(syncRes, isA<SyncAppended>());
        expect(await handleB.readChunk('meta/info'), equals(_utf8('v2')));

        // Trigger compaction on handleA; handleB detects new generation on sync
        await handleA.compact();
        final compactSync = await handleB.sync();
        expect(compactSync, isA<SyncCompacted>());
        expect(handleB.generation, 2);
        expect(await handleB.readChunk('blob/big'), equals(bigBlob));

        // Stress async concurrent commits across both handles
        await Future.wait([
          for (var i = 0; i < 10; i++)
            handleA.putChunk('async/a/$i', _utf8('a-$i')),
          for (var i = 0; i < 10; i++)
            handleB.putChunk('async/b/$i', _utf8('b-$i')),
        ]);

        await handleA.sync();
        await handleB.sync();
        expect(handleA.lastSeq, equals(handleB.lastSeq));
        expect((await handleA.verifyIntegrity()).isValid, isTrue);

        await handleA.close();
        await handleB.close();
      },
    );

    for (final lockMode in ['tempdir', 'adjacent']) {
      test(
        'real multi-process concurrent writers + compaction ($lockMode lock)',
        () async {
          final filePath = '${tempDir.path}/shared_$lockMode.wpk';
          final LockStrategy observerLock = switch (lockMode) {
            'adjacent' => AdjacentLockStrategy(filePath),
            _ => TempDirLockStrategy(filePath),
          };

          final coordinator = await WalPack.openFile(
            filePath,
            options: WalPackOptions(
              appId: 'MPRC',
              lockStrategy: observerLock,
            ),
          );
          await coordinator.putChunk('seed', _utf8('init'));

          const workerCount = 2;
          const perWorkerIters = 15;
          final workerScript =
              '${Directory.current.path}/test/fixtures/mp_worker.dart';

          final procs = await Future.wait([
            for (var w = 0; w < workerCount; w++)
              Process.start(
                Platform.resolvedExecutable,
                [
                  workerScript,
                  filePath,
                  'w$w',
                  '$perWorkerIters',
                  lockMode,
                  if (w == 0) '6' else '0',
                ],
              ),
          ]);

          final stderrFutures = [
            for (final p in procs) utf8.decodeStream(p.stderr),
          ];
          final results = await Future.wait([
            for (final p in procs) p.exitCode,
          ]);
          final stderrLogs = await Future.wait(stderrFutures);
          for (var i = 0; i < results.length; i++) {
            expect(
              results[i],
              0,
              reason: 'worker $i exited non-zero: ${stderrLogs[i]}',
            );
          }

          await coordinator.sync();
          expect(coordinator.generation, greaterThanOrEqualTo(3));
          expect(
            coordinator.lastSeq,
            1 + workerCount * perWorkerIters,
          );
          expect(await coordinator.readChunk('seed'), equals(_utf8('init')));

          for (var w = 0; w < workerCount; w++) {
            for (var i = 0; i < perWorkerIters; i++) {
              final data = await coordinator.readChunk('worker/w$w/item/$i');
              expect(data, equals(_utf8('payload-w$w-$i')));
            }
          }

          final verify = await coordinator.verifyIntegrity();
          expect(verify.isValid, isTrue, reason: verify.errors.join('\n'));
          await coordinator.close();
        },
      );
    }

    test('createIfMissing=false throws WalPackNotFoundException', () async {
      await expectLater(
        () => WalPack.openFile(
          '${tempDir.path}/does_not_exist.wpk',
          options: const WalPackOptions(createIfMissing: false),
        ),
        throwsA(isA<WalPackNotFoundException>()),
      );
    });

    test(
      'recovers and truncates torn WAL tail on real disk file with file lock',
      () async {
        final filePath = '${tempDir.path}/torn_disk.wpk';
        final pack = await WalPack.openFile(filePath);
        await pack.putChunk('k1', _utf8('good-1'));
        await pack.putChunk('k2', _utf8('good-2'));
        final cleanLen = pack.stats.totalBytes;
        await pack.close();

        // Append simulated torn write bytes directly to disk file.
        File(filePath).openSync(mode: FileMode.append)
          ..writeFromSync(Uint8List.fromList([0x50, 0x57, 0x41, 0x4C, 1, 2]))
          ..closeSync();
        expect(File(filePath).lengthSync(), cleanLen + 6);

        final recovered = await WalPack.openFile(filePath);
        expect(recovered.lastSeq, 2);
        expect(recovered.stats.recoveredTornBytes, 6);
        expect(recovered.stats.totalBytes, cleanLen);
        expect(File(filePath).lengthSync(), cleanLen);
        expect(await recovered.readChunk('k2'), equals(_utf8('good-2')));
        await recovered.close();
      },
    );

    test(
      'concurrent open and auto-compaction preserve lock generation and '
      'commits',
      () async {
        final filePath = '${tempDir.path}/auto_compact_race.wpk';
        const autoPolicy = CompactionPolicy.auto(
          minWalBytes: 1,
          maxWalRatio: 0.01,
          maxWalFrames: 2,
        );

        final handleA = await WalPack.openFile(
          filePath,
          options: const WalPackOptions(
            appId: 'RACE',
            compactionPolicy: autoPolicy,
          ),
        );
        await handleA.putChunk('seed', _utf8('v0'));

        final handleB = await WalPack.openFile(
          filePath,
          options: const WalPackOptions(
            expectedAppId: 'RACE',
            compactionPolicy: autoPolicy,
          ),
        );

        // Interleave auto-compacting writes with concurrent fresh opens.
        for (var i = 0; i < 6; i++) {
          final openerFuture = WalPack.openFile(
            filePath,
            options: const WalPackOptions(expectedAppId: 'RACE'),
          );
          await handleA.putChunk('k/a/$i', _utf8('a-$i'));
          await handleB.putChunk('k/b/$i', _utf8('b-$i'));
          final opener = await openerFuture;
          await opener.sync();
          expect(opener.generation, greaterThanOrEqualTo(1));
          await opener.close();
        }

        await handleA.sync();
        await handleB.sync();
        expect(handleA.generation, greaterThanOrEqualTo(3));
        expect(handleB.generation, equals(handleA.generation));
        expect(handleA.lastSeq, 13);
        expect(handleB.lastSeq, 13);

        for (var i = 0; i < 6; i++) {
          expect(await handleA.readChunk('k/a/$i'), equals(_utf8('a-$i')));
          expect(await handleB.readChunk('k/b/$i'), equals(_utf8('b-$i')));
        }
        expect((await handleA.verifyIntegrity()).isValid, isTrue);

        await handleA.close();
        await handleB.close();
      },
    );

    test(
      'ZLibChunkCodec bounds decompressed output against zip-bomb payloads',
      () {
        final codec = ZLibChunkCodec();
        final bigZeros = Uint8List(512 * 1024);
        final compressed = codec.encode(bigZeros);
        expect(compressed.length, lessThan(4096));

        expect(
          () => codec.decode(compressed, 64),
          throwsA(isA<WalPackCodecException>()),
        );
        expect(() => codec.decode(compressed, -1), throwsRangeError);
        expect(codec.decode(compressed, bigZeros.length), equals(bigZeros));
      },
    );

    test(
      'IoStorageBackend validates bounds and AdjacentLockStrategy handles '
      'non-canonical paths',
      () async {
        final filePath = '${tempDir.path}/bounds.wpk';
        final backend = await IoStorageBackend.open(
          filePath,
          createIfMissing: true,
          readOnly: false,
        );
        await backend.writeSegmentsAt(0, [_utf8('hello')]);
        await expectLater(
          () => backend.copyRangeTo(
            sourceOffset: -1,
            length: 1,
            dest: backend,
            destOffset: 0,
          ),
          throwsRangeError,
        );
        await expectLater(
          () => backend.copyRangeTo(
            sourceOffset: 0,
            length: -1,
            dest: backend,
            destOffset: 0,
          ),
          throwsRangeError,
        );
        await expectLater(
          () => backend.truncate(-1),
          throwsRangeError,
        );
        await backend.close();

        // AdjacentLockStrategy shares the same slot even if one caller passes
        // a non-canonical `./` path segment, and closing one preserves lock
        // safety for the other.
        final canonPath = '${tempDir.path}/adj.wpk';
        final nonCanonPath = '${tempDir.path}/./adj.wpk';
        final h1 = await WalPack.openFile(
          canonPath,
          options: WalPackOptions(
            lockStrategy: AdjacentLockStrategy(canonPath),
          ),
        );
        final h2 = await WalPack.openFile(
          nonCanonPath,
          options: WalPackOptions(
            lockStrategy: AdjacentLockStrategy(nonCanonPath),
          ),
        );
        await h1.putChunk('k1', _utf8('v1'));
        await h1.close();

        await h2.sync();
        expect(await h2.readChunk('k1'), equals(_utf8('v1')));
        await h2.putChunk('k2', _utf8('v2'));
        await h2.close();
      },
    );
  });
}

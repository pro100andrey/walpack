import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/testing.dart';
import 'package:walpack/walpack.dart';
import 'package:walpack/walpack_io.dart';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

Future<(WalPack, WalPack)> _twoHandles(SharedMemoryStorage storage) async {
  Future<WalPack> open() => WalPack.open(
    backend: storage.openBackend(),
    options: WalPackOptions(lockStrategy: storage.openLock()),
  );
  final a = await open();
  final b = await open();
  return (a, b);
}

void main() {
  group('CommitBuilder', () {
    test('deletePrefix / deleteRange remove live and pending keys', () async {
      final pack = await WalPack.inMemory();
      await pack.commit((tx) {
        for (final k in ['a/1', 'a/2', 'b/1', 'b/2', 'c/1']) {
          tx.putChunk(k, _utf8(k));
        }
      });
      late int prefixRemoved;
      late int rangeRemoved;
      await pack.commit((tx) {
        tx.putChunk('a/3', _utf8('pending'));
        prefixRemoved = tx.deletePrefix('a/');
        rangeRemoved = tx.deleteRange(
          start: 'b/',
          end: 'b/2',
          includeEnd: true,
        );
      });
      expect(prefixRemoved, 3);
      expect(rangeRemoved, 2);
      expect(pack.keysInRange(), ['c/1']);
      await pack.close();
    });

    test('deleting an absent key is a no-op', () async {
      final pack = await WalPack.inMemory();
      await pack.putChunk('x', _utf8('x'));
      final seq = pack.lastSeq;
      expect(await pack.deleteChunk('missing'), isA<CommitNoOp>());
      expect(pack.lastSeq, seq);
      await pack.close();
    });

    test('skipIfUnchanged skips identical content only', () async {
      final pack = await WalPack.inMemory();
      await pack.putChunk('k', _utf8('v'), intIndexes: {'n': 1});
      expect(
        await pack.putChunk(
          'k',
          _utf8('v'),
          intIndexes: {'n': 1},
          skipIfUnchanged: true,
        ),
        isA<CommitNoOp>(),
      );
      // Same bytes but a different index value must still be written.
      expect(
        await pack.putChunk(
          'k',
          _utf8('v'),
          intIndexes: {'n': 2},
          skipIfUnchanged: true,
        ),
        isA<CommitCommitted>(),
      );
      expect(
        await pack.putChunk(
          'k',
          _utf8('w'),
          intIndexes: {'n': 2},
          skipIfUnchanged: true,
        ),
        isA<CommitCommitted>(),
      );
      expect(pack.queryIntIndex('n', min: 2, max: 2), ['k']);
      await pack.close();
    });
  });

  group('WalPack API', () {
    test('prefix pagination with startAfter', () async {
      final pack = await WalPack.inMemory();
      await pack.commit((tx) {
        for (var i = 0; i < 10; i++) {
          tx.putChunk('p/$i', _utf8('$i'));
        }
        tx.putChunk('q/0', _utf8('q'));
      });
      final pages = <List<String>>[];
      String? cursor;
      while (true) {
        final page = pack.keysWithPrefix('p/', limit: 4, startAfter: cursor);
        if (page.isEmpty) {
          break;
        }
        pages.add(page);
        cursor = page.last;
      }
      expect(pages.map((p) => p.length), [4, 4, 2]);
      final data = await pack.readPrefix('p/', startAfter: 'p/7');
      expect(data.keys, ['p/8', 'p/9']);
      await pack.close();
    });

    test('read results are read-only views', () async {
      final pack = await WalPack.inMemory();
      await pack.putChunk('k', _utf8('abc'), codecId: codecIdNone);
      final single = (await pack.readChunk('k'))!;
      final batch = (await pack.readChunks(['k']))['k']!;
      expect(() => single[0] = 1, throwsUnsupportedError);
      expect(() => batch[0] = 1, throwsUnsupportedError);
      await pack.close();
    });

    test('synchronous accessors throw after close', () async {
      final pack = await WalPack.inMemory();
      await pack.putChunk('k', _utf8('v'));
      await pack.close();
      expect(pack.isClosed, isTrue);
      expect(
        () => pack.containsChunk('k'),
        throwsA(isA<WalPackClosedException>()),
      );
      expect(() => pack.chunkCount, throwsA(isA<WalPackClosedException>()));
      expect(() => pack.stats, throwsA(isA<WalPackClosedException>()));
    });

    test('exportBytes round-trips into a new container', () async {
      final pack = await WalPack.inMemory();
      await pack.putChunk('k', _utf8('v'));
      await pack.appendOp(opType: 1, payload: _utf8('op'));
      final copy = await WalPack.inMemory(
        initialBytes: await pack.exportBytes(),
      );
      expect(await copy.readChunk('k'), _utf8('v'));
      expect(copy.lastSeq, pack.lastSeq);
      expect((await copy.verifyIntegrity()).isValid, isTrue);
      await copy.close();
      await pack.close();
    });

    test('commitWithRetry rebuilds after a concurrent writer', () async {
      final storage = SharedMemoryStorage();
      final (a, b) = await _twoHandles(storage);
      await a.putChunk('counter', Uint8List.fromList([0]));
      await b.sync();

      var attempts = 0;
      final result = await a.commitWithRetry(
        () async {
          attempts++;
          final current = (await a.readChunk('counter'))![0];
          if (attempts == 1) {
            // Another "process" increments in between read and commit.
            await b.putChunk('counter', Uint8List.fromList([current + 10]));
          }
          return current;
        },
        (tx, current) =>
            tx.putChunk('counter', Uint8List.fromList([current + 1])),
      );
      expect(result, isA<CommitCommitted>());
      expect(attempts, 2);
      expect(await a.readChunk('counter'), [11]);
      await a.close();
      await b.close();
    });

    test('commitWithRetry throws after maxAttempts conflicts', () async {
      final storage = SharedMemoryStorage();
      final (a, b) = await _twoHandles(storage);
      var n = 0;
      await expectLater(
        a.commitWithRetry(
          () => b.putChunk('noise', Uint8List.fromList([n++])),
          (tx, _) => tx.putChunk('k', _utf8('v')),
          maxAttempts: 2,
        ),
        throwsA(isA<WalPackConflictException>()),
      );
      await a.close();
      await b.close();
    });

    test('watch emits external commits and closes with the handle', () async {
      final storage = SharedMemoryStorage();
      final (a, b) = await _twoHandles(storage);
      final events = <SyncResult>[];
      final done = Completer<void>();
      a
          .watch(interval: const Duration(milliseconds: 10))
          .listen(
            events.add,
            onDone: done.complete,
          );
      await b.putChunk('k', _utf8('v'));
      await b.compact();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(events, isNotEmpty);
      expect(a.containsChunk('k'), isTrue);
      await a.close();
      await done.future.timeout(const Duration(seconds: 2));
      await b.close();
    });
  });

  group('Review follow-ups', () {
    test('copyTo refuses to overwrite its own backend', () async {
      final pack = await WalPack.inMemory();
      await pack.putChunk('k', _utf8('v'));
      await expectLater(pack.copyTo(pack.backend), throwsArgumentError);
      expect(await pack.readChunk('k'), _utf8('v'));
      await pack.close();
    });

    test('putChunkWith honours skipIfUnchanged', () async {
      final pack = await WalPack.inMemory();
      void encode(BinaryWriter w) => w.writeVarString('same');
      await pack.putChunkWith('k', encode);
      expect(
        await pack.putChunkWith('k', encode, skipIfUnchanged: true),
        isA<CommitNoOp>(),
      );
      await pack.close();
    });

    test('shared-memory reader follows peer compaction without sync', () async {
      final storage = SharedMemoryStorage();
      final (a, b) = await _twoHandles(storage);
      for (var i = 0; i < 20; i++) {
        await a.putChunk('k$i', _utf8('value-$i'), codecId: codecIdNone);
      }
      await b.sync();
      await a.commit((tx) => tx.deletePrefix('k1'));
      await a.compact();
      expect(await b.readChunk('k5'), _utf8('value-5'));
      expect(await b.readChunk('k12'), isNull);
      await a.close();
      await b.close();
    });

    test('negative lockTimeout is rejected', () async {
      await expectLater(
        WalPack.inMemory(
          options: const WalPackOptions(lockTimeout: Duration(seconds: -1)),
        ),
        throwsArgumentError,
      );
    });

    test(
      'commitWithRetry on a read-only handle fails before reading',
      () async {
        final bytes = await (await WalPack.inMemory()).exportBytes();
        final ro = await WalPack.inMemory(
          initialBytes: bytes,
          options: const WalPackOptions(readOnly: true),
        );
        var reads = 0;
        await expectLater(
          ro.commitWithRetry(() async => reads++, (tx, _) {}),
          throwsA(isA<WalPackReadOnlyException>()),
        );
        expect(reads, 0);
        await ro.close();
      },
    );
  });

  group('Errors', () {
    test('app id mismatch prints (none) for containers without one', () async {
      final pack = await WalPack.inMemory();
      final bytes = await pack.exportBytes();
      await pack.close();
      await expectLater(
        WalPack.inMemory(
          initialBytes: bytes,
          options: const WalPackOptions(expectedAppId: 'ABCD'),
        ),
        throwsA(
          isA<WalPackAppIdMismatchException>()
              .having((e) => e.actual, 'actual', isNull)
              .having((e) => e.message, 'message', contains('(none)')),
        ),
      );
    });
  });

  group('Native', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('wpk_api_'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('corrupt open names the file', () async {
      final path = '${dir.path}/junk.wpk';
      File(path).writeAsBytesSync(List<int>.filled(128, 7));
      await expectLater(
        WalPack.openFile(path),
        throwsA(
          isA<WalPackCorruptException>()
              .having((e) => e.path, 'path', path)
              .having((e) => e.message, 'message', contains('Not a walpack')),
        ),
      );
    });

    test('backupToFile writes a consistent, openable copy', () async {
      final path = '${dir.path}/src.wpk';
      final backup = '${dir.path}/backup.wpk';
      final pack = await WalPack.openFile(path);
      await pack.putChunk('k', _utf8('v'));
      await pack.backupToFile(backup);
      await pack.putChunk('k2', _utf8('later'));
      expect(
        () => pack.backupToFile(path),
        throwsArgumentError,
      );
      await pack.close();

      final copy = await WalPack.openFile(
        backup,
        options: const WalPackOptions(readOnly: true),
      );
      expect(copy.keysInRange(), ['k']);
      await copy.close();
      expect(
        dir.listSync().map((e) => e.uri.pathSegments.last),
        isNot(contains(endsWith('.tmp'))),
      );
    });

    test('concurrent backups to one path do not collide', () async {
      final pack = await WalPack.openFile('${dir.path}/src.wpk');
      await pack.putChunk('k', _utf8('v'));
      final target = '${dir.path}/b.wpk';
      await Future.wait([pack.backupToFile(target), pack.backupToFile(target)]);
      await pack.close();
      final copy = await WalPack.openFile(target);
      expect(copy.keysInRange(), ['k']);
      await copy.close();
    });

    test(
      'lockTimeout fails fast when another process holds the lock',
      () async {
        final path = '${dir.path}/locked.wpk';
        final setup = await WalPack.openFile(path);
        await setup.close();

        final holder = await Process.start(Platform.resolvedExecutable, [
          'test/fixtures/hold_lock.dart',
          '$path.lock',
        ]);
        await holder.stdout
            .transform(utf8.decoder)
            .firstWhere((line) => line.contains('locked'));
        try {
          final sw = Stopwatch()..start();
          await expectLater(
            WalPack.openFile(
              path,
              options: const WalPackOptions(
                lockTimeout: Duration(milliseconds: 200),
              ),
            ),
            throwsA(isA<WalPackLockException>()),
          );
          expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
        } finally {
          await holder.stdin.close();
          await holder.exitCode;
        }
      },
      testOn: 'vm',
    );
  });
}

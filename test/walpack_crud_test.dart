import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/walpack.dart';

Uint8List _utf8(String text) => Uint8List.fromList(utf8.encode(text));

final class _FlushCountingBackend implements StorageBackend {
  _FlushCountingBackend(this.inner);

  final MemoryStorageBackend inner;
  var flushCount = 0;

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
  Future<void> flush() {
    flushCount++;
    return inner.flush();
  }

  @override
  Future<void> atomicReplace(
    Future<void> Function(StorageBackend temp) buildTemp,
  ) => inner.atomicReplace(buildTemp);

  @override
  Future<void> reopen() => inner.reopen();

  @override
  Future<void> close() => inner.close();
}

void main() {
  group('WalPack CRUD, Codecs, Ops & OCC', () {
    test('roundtrips typed chunks, blobs, ops, and reopens cleanly', () async {
      final backend = MemoryStorageBackend();
      final pack = await WalPack.open(
        backend: backend,
        options: const WalPackOptions(appId: 'PICO'),
      );

      expect(pack.appId, 'PICO');
      expect(pack.generation, 1);
      expect(pack.lastSeq, 0);
      expect(pack.chunkCount, 0);

      // Empty commit yields CommitNoOp
      final noop = await pack.commit((tx) {});
      expect(noop, isA<CommitNoOp>());
      expect(pack.lastSeq, 0);

      // Commit structured pro_binary chunk + blob + WAL op
      final repetitive = _utf8('FrameNode(x=10,y=20,w=100,h=40)\n' * 100);
      final res = await pack.commit((tx) {
        tx
          ..putChunkWith('page/home', (w) {
            w
              ..writeVarUint(2)
              ..writeVarString('Button')
              ..writeFloat64(12.5);
          }, codecId: codecIdNone)
          ..putChunk('page/large_text', repetitive, codecId: codecIdLz4)
          ..appendOpWith(
            opType: 101,
            encode: (w) => w
              ..writeVarString('setProp')
              ..writeInt32(-42),
          );
        expect(tx.containsKey('page/home'), isTrue);
        expect(
          tx.putBlobIfAbsent('asset/logo', Uint8List.fromList([1, 2, 3])),
          isTrue,
        );
        expect(
          tx.putBlobIfAbsent('asset/logo', Uint8List.fromList([4, 5, 6])),
          isFalse,
        );
      });

      expect(res, isA<CommitCommitted>());
      expect(pack.lastSeq, 1);
      expect(pack.chunkCount, 3);

      // Compressed chunk actually shrunk using LZ4
      final largeMeta = pack.chunkMeta('page/large_text')!;
      expect(largeMeta.codecId, codecIdLz4);
      expect(largeMeta.storedLength, lessThan(largeMeta.rawLength));

      // Typed read via pro_binary
      final pageTuple = await pack.readChunkWith('page/home', (r) {
        final count = r.readVarUint();
        final name = r.readVarString();
        final width = r.readFloat64();
        return (count: count, name: name, width: width);
      });
      expect(pageTuple, (count: 2, name: 'Button', width: 12.5));

      expect(await pack.readChunk('page/large_text'), equals(repetitive));
      expect(await pack.readChunk('asset/logo'), equals([1, 2, 3]));
      expect(await pack.readChunk('missing'), isNull);

      final ops = await pack.readOps();
      expect(ops.length, 1);
      expect(ops.single.seq, 1);
      expect(ops.single.opType, 101);

      final verify = await pack.verifyIntegrity();
      expect(verify.isValid, isTrue);
      expect(verify.verifiedChunks, 3);
      expect(verify.verifiedWalFrames, 1);

      final snapshotBytes = backend.toBytes();
      await pack.close();
      expect(pack.isClosed, isTrue);
      await expectLater(
        () => pack.readChunk('page/home'),
        throwsA(isA<WalPackClosedException>()),
      );

      // Reopen from raw serialized bytes
      final reopened = await WalPack.inMemory(
        initialBytes: snapshotBytes,
        options: const WalPackOptions(expectedAppId: 'PICO'),
      );
      expect(reopened.lastSeq, 1);
      expect(await reopened.readChunk('page/large_text'), equals(repetitive));
      expect((await reopened.verifyIntegrity()).isValid, isTrue);
      await reopened.close();
    });

    test(
      'automatically falls back to none when compression does not shrink',
      () async {
        final rng = Random(1234);
        final randomBytes = Uint8List.fromList(
          List<int>.generate(4096, (_) => rng.nextInt(256)),
        );
        final pack = await WalPack.inMemory();
        await pack.putChunk('blob/random', randomBytes);
        expect(pack.chunkMeta('blob/random')!.codecId, codecIdNone);
        expect(await pack.readChunk('blob/random'), equals(randomBytes));
        await pack.close();
      },
    );

    test(
      'supports ZLib codec on native and custom codecs cleanly',
      () async {
        final pack = await WalPack.inMemory();
        final payload = _utf8('{"nodes":[' * 120);
        await pack.putChunk('doc/zlib', payload, codecId: codecIdZlib);
        final meta = pack.chunkMeta('doc/zlib')!;
        expect(meta.codecId, codecIdZlib);
        expect(meta.storedLength, lessThan(payload.length));
        expect(await pack.readChunk('doc/zlib'), equals(payload));
        await pack.close();
      },
      testOn: 'vm',
    );

    test(
      'handles deletes, overwrites, OCC conflicts, and appId checks',
      () async {
        final pack = await WalPack.inMemory(
          options: const WalPackOptions(appId: 'TEST'),
        );

        await pack.putChunk('a', _utf8('v1'));
        await pack.putChunk('b', _utf8('v1'));
        await pack.commit((tx) {
          tx
            ..putChunk('a', _utf8('v2'))
            ..deleteChunk('b')
            ..appendOp(opType: 1, payload: Uint8List.fromList([9]));
        });

        expect(pack.lastSeq, 3);
        expect(await pack.readChunk('a'), equals(_utf8('v2')));
        expect(await pack.readChunk('b'), isNull);
        expect(pack.containsChunk('b'), isFalse);

        // Optimistic concurrency conflict detection
        final conflict = await pack.appendOp(
          opType: 2,
          payload: Uint8List.fromList([7]),
          expectedSeq: 1,
        );
        expect(conflict, isA<CommitConflict>());
        final c = conflict as CommitConflict;
        expect(c.expectedSeq, 1);
        expect(c.actualSeq, 3);
        expect(c.missingFrames.length, 2);
        expect(c.wasCompacted, isFalse);

        await pack.close();

        // Wrong expectedAppId throws typed error
        final backend = MemoryStorageBackend();
        final seed = await WalPack.open(
          backend: backend,
          options: const WalPackOptions(appId: 'ABCD'),
        );
        await seed.close();

        await expectLater(
          () => WalPack.open(
            backend: MemoryStorageBackend.fromBytes(backend.toBytes()),
            options: const WalPackOptions(expectedAppId: 'WXYZ'),
          ),
          throwsA(isA<WalPackAppIdMismatchException>()),
        );
      },
    );

    test('readOnly mode forbids mutations', () async {
      final base = await WalPack.inMemory();
      await base.putChunk('k', _utf8('val'));
      final bytes = (base.backend as MemoryStorageBackend).toBytes();
      await base.close();

      final ro = await WalPack.inMemory(
        initialBytes: bytes,
        options: const WalPackOptions(readOnly: true),
      );
      expect(await ro.readChunk('k'), equals(_utf8('val')));
      await expectLater(
        () => ro.putChunk('k2', _utf8('v2')),
        throwsA(isA<WalPackReadOnlyException>()),
      );
      await expectLater(ro.compact, throwsA(isA<WalPackReadOnlyException>()));
      await ro.close();
    });

    test(
      'readCacheBytes caches LRU unmodifiable views and invalidates',
      () async {
        final pack = await WalPack.inMemory(
          options: const WalPackOptions(readCacheBytes: 12),
        );
        await pack.commit((tx) {
          tx
            ..putChunk('a', _utf8('111111'), codecId: codecIdNone) // 6B
            ..putChunk('b', _utf8('222222'), codecId: codecIdNone) // 6B
            ..putChunk('big', _utf8('0123456789ABCDEF'), codecId: codecIdNone);
        });

        final hitA = await pack.readChunk('a');
        expect(hitA, equals(_utf8('111111')));
        expect(() => hitA![0] = 99, throwsUnsupportedError);

        // Filling 'b' reaches 12B, then touching/evicting keeps LRU order intact.
        await pack.putChunk('c', _utf8('333333'), codecId: codecIdNone);
        await pack.readChunk('b'); // recent
        await pack.readChunk('a'); // touch 'a'
        await pack.readChunk('c'); // evicts 'b' since 'a' was touched after 'b'
        expect(await pack.readChunk('b'), equals(_utf8('222222')));
        expect(await pack.readChunk('big'), equals(_utf8('0123456789ABCDEF')));

        // Mutations & compaction invalidate stale cached entries.
        await pack.putChunk('a', _utf8('AAAAAA'), codecId: codecIdNone);
        expect(await pack.readChunk('a'), equals(_utf8('AAAAAA')));
        await pack.deleteChunk('a');
        expect(await pack.readChunk('a'), isNull);
        await pack.compact();
        expect(await pack.readChunk('c'), equals(_utf8('333333')));

        final batch = await pack.readChunks(['b', 'c', 'missing', 'b']);
        expect(batch.keys.toSet(), equals({'b', 'c'}));
        expect(batch['b'], equals(_utf8('222222')));
        expect(batch['c'], equals(_utf8('333333')));
        await pack.close();
      },
    );

    test('dirty tracking avoids redundant flush on clean read/close', () async {
      final mem = MemoryStorageBackend();
      final initPack = await WalPack.open(backend: mem);
      await initPack.putChunk('k', _utf8('v1'));
      final snapshot = mem.toBytes();
      await initPack.close();

      // Reopen and only read: close() must not flush.
      final countingRead = _FlushCountingBackend(
        MemoryStorageBackend.fromBytes(snapshot),
      );
      final readPack = await WalPack.open(backend: countingRead);
      expect(await readPack.readChunk('k'), equals(_utf8('v1')));
      await readPack.close();
      expect(countingRead.flushCount, 0);

      // Put with flush=true: close() must not trigger an extra flush.
      final countingSyncWrite = _FlushCountingBackend(
        MemoryStorageBackend.fromBytes(snapshot),
      );
      final syncPack = await WalPack.open(backend: countingSyncWrite);
      await syncPack.putChunk('k2', _utf8('v2'), flush: true);
      expect(countingSyncWrite.flushCount, 1);
      await syncPack.close();
      expect(countingSyncWrite.flushCount, 1);

      // Put with flush=false: close() flushes the buffered write once.
      final countingAsyncWrite = _FlushCountingBackend(
        MemoryStorageBackend.fromBytes(snapshot),
      );
      final asyncPack = await WalPack.open(
        backend: countingAsyncWrite,
        options: const WalPackOptions(flushOnCommit: false),
      );
      await asyncPack.putChunk('k2', _utf8('v2'));
      expect(countingAsyncWrite.flushCount, 0);
      await asyncPack.close();
      expect(countingAsyncWrite.flushCount, 1);
    });

    test(
      'MemoryStorageBackend isolates readAt slices and validates copyRangeTo',
      () async {
        final mem = MemoryStorageBackend();
        final pack = await WalPack.open(
          backend: mem,
          options: const WalPackOptions(
            defaultCodecId: codecIdNone,
          ),
        );
        await pack.putChunk('plain', _utf8('abcdef'));
        await pack.compact();

        // Read results are read-only views: mutation cannot corrupt storage.
        final slice = (await pack.readChunk('plain'))!;
        expect(() => slice[0] = 0x58, throwsUnsupportedError);
        expect(await pack.readChunk('plain'), equals(_utf8('abcdef')));
        expect((await pack.verifyIntegrity()).isValid, isTrue);

        await expectLater(
          () => mem.copyRangeTo(
            sourceOffset: 0,
            length: -1,
            dest: mem,
            destOffset: 0,
          ),
          throwsRangeError,
        );
        await expectLater(
          () => mem.copyRangeTo(
            sourceOffset: 0,
            length: 0,
            dest: mem,
            destOffset: -1,
          ),
          throwsRangeError,
        );
        await pack.close();
      },
    );

    test(
      'appendOpWith validates open and writable before calling encode',
      () async {
        final roMem = MemoryStorageBackend();
        final seed = await WalPack.open(backend: roMem);
        await seed.putChunk('k', _utf8('v'));
        final snapshot = roMem.toBytes();
        await seed.close();

        final roPack = await WalPack.open(
          backend: MemoryStorageBackend.fromBytes(snapshot),
          options: const WalPackOptions(readOnly: true),
        );
        var encodeCalled = false;
        expect(
          () => roPack.appendOpWith(
            opType: 1,
            encode: (_) => encodeCalled = true,
          ),
          throwsA(isA<WalPackReadOnlyException>()),
        );
        expect(encodeCalled, isFalse);
        await roPack.close();

        expect(
          () => roPack.appendOpWith(
            opType: 1,
            encode: (_) => encodeCalled = true,
          ),
          throwsA(isA<WalPackClosedException>()),
        );
        expect(encodeCalled, isFalse);
      },
    );

    test('CommitBuilder.putBlobIfAbsent forwards secondary indexes', () async {
      final pack = await WalPack.inMemory();
      late bool insertedFirst;
      late bool insertedSecond;
      await pack.commit((tx) {
        insertedFirst = tx.putBlobIfAbsent(
          'blob/1',
          _utf8('payload-1'),
          intIndexes: const {'size': 9},
          stringIndexes: const {'mime': 'image/png'},
        );
        insertedSecond = tx.putBlobIfAbsent(
          'blob/1',
          _utf8('payload-2'),
          intIndexes: const {'size': 999},
          stringIndexes: const {'mime': 'text/plain'},
        );
      });

      expect(insertedFirst, isTrue);
      expect(insertedSecond, isFalse);
      expect(pack.queryIntIndex('size', min: 9, max: 9), equals(['blob/1']));
      expect(
        pack.queryStringIndex('mime', prefix: 'image/'),
        equals(['blob/1']),
      );
      await pack.close();
    });
  });
}

import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/walpack.dart';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  group('WalPack Copy-on-Write Compaction', () {
    test(
      'reclaims overwritten/deleted chunks and advances generation',
      () async {
        final backend = MemoryStorageBackend();
        final pack = await WalPack.open(
          backend: backend,
          options: const WalPackOptions(appId: 'CMP1'),
        );

        final bloat = Uint8List(64 * 1024)..fillRange(0, 64 * 1024, 0x42);
        for (var i = 0; i < 6; i++) {
          await pack.putChunk('key/$i', bloat, codecId: codecIdNone);
        }
        // Overwrite some keys multiple times and delete others.
        await pack.putChunk('key/0', _utf8('final-0'));
        await pack.putChunk('key/1', _utf8('final-1'));
        await pack.deleteChunk('key/2');
        await pack.deleteChunk('key/3');

        final sizeBefore = pack.stats.totalBytes;
        expect(pack.stats.walFrameCount, 10);
        expect(pack.stats.generation, 1);

        final afterStats = await pack.compact();
        expect(afterStats.generation, 2);
        expect(afterStats.baseSeq, 10);
        expect(afterStats.walFrameCount, 0);
        expect(afterStats.walBytes, 0);
        expect(afterStats.walChunkCount, 0);
        expect(afterStats.totalBytes, lessThan(sizeBefore ~/ 2));

        expect(await pack.readChunk('key/0'), equals(_utf8('final-0')));
        expect(await pack.readChunk('key/1'), equals(_utf8('final-1')));
        expect(await pack.readChunk('key/2'), isNull);
        expect(await pack.readChunk('key/3'), isNull);
        expect(await pack.readChunk('key/4'), equals(bloat));
        expect(await pack.readChunk('key/5'), equals(bloat));
        expect((await pack.verifyIntegrity()).isValid, isTrue);

        // Continue writing after compaction; sequence numbers advance.
        await pack.putChunk('key/6', _utf8('post-compact'));
        expect(pack.lastSeq, 11);

        final bytes = backend.toBytes();
        await pack.close();

        final reopened = await WalPack.inMemory(initialBytes: bytes);
        expect(reopened.generation, 2);
        expect(reopened.baseSeq, 10);
        expect(reopened.lastSeq, 11);
        expect(
          await reopened.readChunk('key/6'),
          equals(_utf8('post-compact')),
        );
        expect((await reopened.verifyIntegrity()).isValid, isTrue);
        await reopened.close();
      },
    );

    test('supports rewrite hook and retainOpsAfterSeq history', () async {
      final pack = await WalPack.inMemory();

      await pack.commit((tx) {
        tx
          ..putChunk('a', _utf8('one'))
          ..appendOp(opType: 1, payload: _utf8('op-1'));
      });
      await pack.appendOp(opType: 2, payload: _utf8('op-2'));
      await pack.appendOp(opType: 3, payload: _utf8('op-3'));
      await pack.commit((tx) {
        tx
          ..putChunk('b', _utf8('drop-me'))
          ..appendOp(opType: 4, payload: _utf8('op-4'));
      });

      final stats = await pack.compact(
        retainOpsAfterSeq: 2,
        rewrite: (b) {
          b
            ..putChunk('a', _utf8('rewritten-one'))
            ..putChunk('c', _utf8('added-in-compact'))
            ..deleteChunk('b');
        },
      );

      expect(stats.generation, 2);
      expect(stats.baseSeq, 2);
      expect(stats.lastSeq, 4);
      expect(stats.walFrameCount, 2);

      expect(await pack.readChunk('a'), equals(_utf8('rewritten-one')));
      expect(await pack.readChunk('b'), isNull);
      expect(await pack.readChunk('c'), equals(_utf8('added-in-compact')));

      final ops = await pack.readOps();
      expect(ops.map((o) => o.seq).toList(), [3, 4]);
      expect(ops.map((o) => utf8.decode(o.payload)).toList(), [
        'op-3',
        'op-4',
      ]);
      expect((await pack.verifyIntegrity()).isValid, isTrue);
      await pack.close();
    });

    test(
      'triggers automatic compaction based on CompactionPolicy.auto',
      () async {
        final pack = await WalPack.inMemory(
          options: const WalPackOptions(
            compactionPolicy: CompactionPolicy.auto(maxWalFrames: 4),
          ),
        );

        for (var i = 1; i <= 3; i++) {
          await pack.putChunk('k$i', _utf8('value-$i'));
          expect(pack.generation, 1);
        }

        // 4th frame triggers auto-compaction immediately after commit
        await pack.putChunk('k4', _utf8('value-4'));
        expect(pack.generation, 2);
        expect(pack.stats.walFrameCount, 0);
        expect(pack.lastSeq, 4);
        expect(pack.chunkCount, 4);
        expect((await pack.verifyIntegrity()).isValid, isTrue);
        await pack.close();
      },
    );
  });
}

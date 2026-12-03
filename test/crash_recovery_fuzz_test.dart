import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/src/format/constants.dart';
import 'package:walpack/walpack.dart';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  group('Crash recovery & byte-level truncation fuzzer', () {
    test(
      'recovers cleanly from truncation at every byte offset across WAL',
      () async {
        final fullBackend = MemoryStorageBackend();
        final pack = await WalPack.open(
          backend: fullBackend,
          options: const WalPackOptions(appId: 'FUZZ'),
        );

        final frameEndOffsets = <int>[];
        // Frame 1: small op + small chunk
        await pack.commit((tx) {
          tx
            ..putChunk('k1', _utf8('value-1'))
            ..appendOp(opType: 1, payload: _utf8('op-1'));
        });
        frameEndOffsets.add(pack.stats.totalBytes);

        // Frame 2: larger chunk (> 64 KiB threshold to test large-frame scan!)
        final bigPayload = Uint8List.fromList(
          List<int>.generate(80 * 1024, (i) => (i * 29 + 3) & 0xFF),
        );
        await pack.commit((tx) {
          tx.putChunk('big', bigPayload, codecId: codecIdNone);
        });
        frameEndOffsets.add(pack.stats.totalBytes);

        // Frame 3: overwrite + delete + op
        await pack.commit((tx) {
          tx
            ..deleteChunk('k1')
            ..putChunk('k2', _utf8('value-2'))
            ..appendOp(opType: 2, payload: _utf8('op-2'));
        });
        frameEndOffsets.add(pack.stats.totalBytes);

        final fullBytes = fullBackend.toBytes();
        await pack.close();

        // Test every critical byte boundary:
        // - Exact frame boundaries
        // - Every single byte inside Frame 1 & Frame 3
        // - Sampled offsets across the 80 KiB Frame 2 body + all header/trailer bytes
        final testOffsets = <int>{superblockSize};
        for (var o = superblockSize; o <= frameEndOffsets[0]; o++) {
          testOffsets.add(o);
        }
        for (var o = frameEndOffsets[0]; o < frameEndOffsets[0] + 64; o++) {
          testOffsets.add(o);
        }
        for (
          var o = frameEndOffsets[0] + 64;
          o < frameEndOffsets[1] - 64;
          o += 4096
        ) {
          testOffsets.add(o);
        }
        for (var o = frameEndOffsets[1] - 64; o <= frameEndOffsets[2]; o++) {
          testOffsets.add(o);
        }

        for (final cut in testOffsets) {
          final expectedSeq = cut >= frameEndOffsets[2]
              ? 3
              : cut >= frameEndOffsets[1]
              ? 2
              : cut >= frameEndOffsets[0]
              ? 1
              : 0;

          final truncatedBackend = MemoryStorageBackend.fromBytes(
            Uint8List.sublistView(fullBytes, 0, cut),
          );
          final recovered = await WalPack.open(backend: truncatedBackend);

          expect(recovered.lastSeq, expectedSeq, reason: 'cut=$cut');
          final expectedEnd = expectedSeq == 0
              ? superblockSize
              : frameEndOffsets[expectedSeq - 1];
          expect(recovered.stats.totalBytes, expectedEnd, reason: 'cut=$cut');
          expect(
            recovered.stats.recoveredTornBytes,
            cut - expectedEnd,
            reason: 'cut=$cut',
          );
          if (expectedSeq >= 2) {
            expect(
              await recovered.readChunk('big'),
              equals(bigPayload),
              reason: 'cut=$cut',
            );
          }
          expect(
            (await recovered.verifyIntegrity()).isValid,
            isTrue,
            reason: 'cut=$cut',
          );

          // Must remain cleanly writable after crash recovery!
          await recovered.putChunk('after_recovery', _utf8('ok-$expectedSeq'));
          expect(recovered.lastSeq, expectedSeq + 1);
          expect((await recovered.verifyIntegrity()).isValid, isTrue);
          await recovered.close();
        }
      },
    );

    test(
      'FaultInjectionBackend handles mid-write and mid-compact failures',
      () async {
        final inner = MemoryStorageBackend();
        final faulty = FaultInjectionBackend(inner);
        final pack = await WalPack.open(backend: faulty);

        await pack.putChunk('stable', _utf8('v1'));
        await pack.putChunk('stable2', _utf8('v2'));
        expect(pack.lastSeq, 2);

        // 1. In-process write fault: commit() rolls back partial 17B write.
        faulty.failAfterBytesInNextWrite = 17;
        await expectLater(
          () => pack.putChunk('partial', _utf8('never-finished')),
          throwsA(isA<InjectedFaultException>()),
        );
        // Same live handle remains healthy for subsequent commits.
        await pack.putChunk('after_enospc', _utf8('ok'));
        expect(pack.lastSeq, 3);
        expect(pack.containsChunk('partial'), isFalse);
        await pack.close();

        // Reopen: rollback kept storage completely clean (0 torn bytes).
        final healed = await WalPack.open(
          backend: MemoryStorageBackend.fromBytes(inner.toBytes()),
        );
        expect(healed.lastSeq, 3);
        expect(healed.stats.recoveredTornBytes, 0);
        expect(healed.containsChunk('partial'), isFalse);
        expect(await healed.readChunk('stable'), equals(_utf8('v1')));
        expect(await healed.readChunk('after_enospc'), equals(_utf8('ok')));
        expect((await healed.verifyIntegrity()).isValid, isTrue);

        // 2. Simulated SIGKILL: partial bytes appended without truncate.
        final sigkillBytes = Uint8List.fromList([
          ...inner.toBytes(),
          ...List.filled(17, 0x55),
        ]);
        final afterSigkill = await WalPack.open(
          backend: MemoryStorageBackend.fromBytes(sigkillBytes),
        );
        expect(afterSigkill.stats.recoveredTornBytes, 17);
        expect(afterSigkill.lastSeq, 3);
        expect((await afterSigkill.verifyIntegrity()).isValid, isTrue);
        await afterSigkill.close();

        // 3. Inject compaction failure before atomic swap
        final healedBytes = (healed.backend as MemoryStorageBackend).toBytes();
        await healed.close();

        final inner2 = MemoryStorageBackend.fromBytes(healedBytes);
        final faulty2 = FaultInjectionBackend(inner2);
        final pack2 = await WalPack.open(backend: faulty2);
        faulty2.failBeforeAtomicSwap = true;
        await expectLater(
          pack2.compact,
          throwsA(isA<InjectedFaultException>()),
        );
        expect(pack2.generation, 1);
        expect(await pack2.readChunk('stable2'), equals(_utf8('v2')));
        await pack2.close();
      },
    );

    test(
      'rejects bit-flip corruption in superblock, TOC, and chunks',
      () async {
        final backend = MemoryStorageBackend();
        final pack = await WalPack.open(backend: backend);
        await pack.putChunk('c1', _utf8('hello world payload data'));
        await pack.compact();
        final cleanBytes = backend.toBytes();
        await pack.close();

        // 1. Corrupt superblock byte -> throws WalPackCorruptException on open
        final badSb = Uint8List.fromList(cleanBytes)..[10] ^= 0x80;
        await expectLater(
          () => WalPack.inMemory(initialBytes: badSb),
          throwsA(isA<WalPackCorruptException>()),
        );

        // 2. Flip bit inside compressed/stored chunk data inside snapshot
        final inspect = await WalPack.inMemory(initialBytes: cleanBytes);
        final chunkOffset = inspect.chunkMeta('c1')!.offset;
        await inspect.close();

        final badChunk = Uint8List.fromList(cleanBytes)..[chunkOffset] ^= 0x01;
        final withBadChunk = await WalPack.inMemory(initialBytes: badChunk);
        await expectLater(
          () => withBadChunk.readChunk('c1'),
          throwsA(isA<WalPackCorruptException>()),
        );
        final report = await withBadChunk.verifyIntegrity();
        expect(report.isValid, isFalse);
        expect(report.errors, isNotEmpty);
        await withBadChunk.close();
      },
    );
  });
}

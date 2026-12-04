import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/walpack.dart';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

Uint8List _randomPayload(Random rng, int len, {required bool compressible}) {
  if (len == 0) {
    return Uint8List(0);
  }
  if (!compressible) {
    return Uint8List.fromList(
      List<int>.generate(len, (_) => rng.nextInt(256)),
    );
  }
  final period = 1 + rng.nextInt(24);
  final base = List<int>.generate(period, (_) => rng.nextInt(64) + 32);
  return Uint8List.fromList(
    List<int>.generate(len, (i) => base[i % period]),
  );
}

void main() {
  group('Oracle Randomized Soak & Fault Recovery Fuzzer', () {
    test(
      'maintains exact state parity across 2,500 mixed mutations, '
      'compactions, reopens, and injected crashes',
      () async {
        final rng = Random(20261201);
        final oracleChunks = <String, Uint8List>{};
        final oracleOps = <({int seq, int opType, Uint8List payload})>[];

        var inner = MemoryStorageBackend();
        var faulty = FaultInjectionBackend(inner);
        var pack = await WalPack.open(
          backend: faulty,
          options: const WalPackOptions(
            appId: 'SOAK',
            minCompressBytes: 64,
          ),
        );

        Future<void> verifyAgainstOracle({bool fullCheck = false}) async {
          expect(pack.chunkCount, oracleChunks.length);
          expect(pack.chunkKeys.toSet(), equals(oracleChunks.keys.toSet()));

          final actualOps = await pack.readOps();
          final expectedTailOps = oracleOps
              .where((o) => o.seq > pack.baseSeq)
              .toList();
          expect(actualOps.length, expectedTailOps.length);
          for (var i = 0; i < actualOps.length; i++) {
            expect(actualOps[i].seq, expectedTailOps[i].seq);
            expect(actualOps[i].opType, expectedTailOps[i].opType);
            expect(actualOps[i].payload, equals(expectedTailOps[i].payload));
          }

          if (fullCheck) {
            for (final entry in oracleChunks.entries) {
              expect(await pack.readChunk(entry.key), equals(entry.value));
            }
            final verification = await pack.verifyIntegrity();
            expect(
              verification.isValid,
              isTrue,
              reason: verification.errors.join('\n'),
            );
          }
        }

        const keySpace = 40;
        final codecs = [
          codecIdNone,
          codecIdLz4,
          if (CodecRegistry.standard()[codecIdZlib] != null) codecIdZlib,
        ];

        for (var step = 0; step < 2500; step++) {
          final action = rng.nextInt(100);
          final key = 'k_${rng.nextInt(keySpace)}';
          final codec = codecs[rng.nextInt(codecs.length)];

          if (action < 32) {
            // Put chunk (mix empty, small, medium compressible & random)
            final len = switch (rng.nextInt(5)) {
              0 => 0,
              1 => 1 + rng.nextInt(60),
              2 => 64 + rng.nextInt(1024),
              3 => 1024 + rng.nextInt(8192),
              _ => 128 + rng.nextInt(512),
            };
            final data = _randomPayload(
              rng,
              len,
              compressible: rng.nextBool(),
            );
            await pack.putChunk(key, data, codecId: codec);
            oracleChunks[key] = data;
          } else if (action < 44) {
            // Typed putChunkWith
            final n = rng.nextInt(10000);
            final label = 'item-$step-${rng.nextInt(99)}';
            await pack.putChunkWith(
              key,
              (w) => w
                ..writeVarUint(n)
                ..writeVarString(label)
                ..writeFloat64(n * 0.5),
              codecId: codec,
            );
            final expected = await pack.readChunk(key);
            expect(expected, isNotNull);
            oracleChunks[key] = expected!;
          } else if (action < 54) {
            // Deduplicated putBlobIfAbsent
            final blobKey = 'blob/${rng.nextInt(25)}';
            final blobData = _randomPayload(
              rng,
              32 + rng.nextInt(512),
              compressible: false,
            );
            late bool wasAdded;
            await pack.commit((tx) {
              wasAdded = tx.putBlobIfAbsent(blobKey, blobData);
            });
            expect(wasAdded, !oracleChunks.containsKey(blobKey));
            oracleChunks.putIfAbsent(blobKey, () => blobData);
          } else if (action < 64) {
            // Delete chunk
            await pack.deleteChunk(key);
            oracleChunks.remove(key);
          } else if (action < 80) {
            // Single-op fast path (appendOp / appendOpWith)
            final opType = 1 + rng.nextInt(200);
            final opPayload = _randomPayload(
              rng,
              rng.nextInt(300),
              compressible: rng.nextBool(),
            );
            final res = await pack.appendOp(
              opType: opType,
              payload: opPayload,
              codecId: rng.nextBool() ? codecIdNone : codecIdLz4,
            );
            final committed = res as CommitCommitted;
            oracleOps.add((
              seq: committed.seq,
              opType: opType,
              payload: opPayload,
            ));
          } else if (action < 90) {
            // Multi-item batch transaction
            final k2 = 'k_${rng.nextInt(keySpace)}';
            final d1 = _randomPayload(rng, 180, compressible: true);
            final opData = _utf8('batch-$step');
            final res = await pack.commit((tx) {
              tx
                ..putChunk(key, d1, codecId: codec)
                ..deleteChunk(k2)
                ..appendOp(opType: 99, payload: opData);
            });
            oracleChunks[key] = d1;
            if (k2 != key) {
              oracleChunks.remove(k2);
            }
            final committed = res as CommitCommitted;
            oracleOps.add((seq: committed.seq, opType: 99, payload: opData));
          } else if (action < 95) {
            // CoW compaction (alternating full prune vs op retention)
            final retainSeq = rng.nextBool() && pack.lastSeq > 5
                ? pack.lastSeq - rng.nextInt(5)
                : null;
            if (rng.nextInt(4) == 0 && oracleChunks.isNotEmpty) {
              final dropKey = oracleChunks.keys.first;
              final newVal = _utf8('rewrite-$step');
              await pack.compact(
                retainOpsAfterSeq: retainSeq,
                rewrite: (b) {
                  b
                    ..deleteChunk(dropKey)
                    ..putChunk('rewritten/latest', newVal);
                },
              );
              oracleChunks
                ..remove(dropKey)
                ..['rewritten/latest'] = newVal;
            } else {
              await pack.compact(retainOpsAfterSeq: retainSeq);
            }
          } else if (action < 98) {
            // Simulated soft ENOSPC/write fault + rollback verification
            faulty.failAfterBytesInNextWrite = 1 + rng.nextInt(40);
            try {
              await pack.putChunk('never_$step', _utf8('should-rollback'));
              fail('Expected InjectedFaultException');
            } on InjectedFaultException {
              // Live state must remain intact and writable!
            }
          } else {
            // Simulated SIGKILL torn bytes + fresh reopen
            final tornLen = 1 + rng.nextInt(30);
            final cleanBytes = inner.toBytes();
            final withTorn = Uint8List.fromList([
              ...cleanBytes,
              for (var t = 0; t < tornLen; t++) rng.nextInt(256),
            ]);
            await pack.close();
            inner = MemoryStorageBackend.fromBytes(withTorn);
            faulty = FaultInjectionBackend(inner);
            pack = await WalPack.open(
              backend: faulty,
              options: const WalPackOptions(
                expectedAppId: 'SOAK',
                minCompressBytes: 64,
              ),
            );
            expect(pack.stats.recoveredTornBytes, tornLen);
          }

          if (step % 250 == 249) {
            await verifyAgainstOracle(fullCheck: true);
          }
        }

        await verifyAgainstOracle(fullCheck: true);
        await pack.close();
      },
    );
  });
}

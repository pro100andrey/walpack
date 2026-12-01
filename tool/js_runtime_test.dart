import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:walpack/src/format/safe_uint64.dart';
import 'package:walpack/walpack.dart';

void _expect(bool condition, String message) {
  if (!condition) {
    throw StateError('JS runtime check failed: $message');
  }
}

void _expectBytesEqual(Uint8List actual, Uint8List expected, String label) {
  _expect(
    actual.length == expected.length,
    '$label length mismatch: ${actual.length} != ${expected.length}',
  );
  for (var i = 0; i < actual.length; i++) {
    if (actual[i] != expected[i]) {
      throw StateError(
        '$label byte mismatch at $i: ${actual[i]} != ${expected[i]}',
      );
    }
  }
}

Future<void> main() async {
  // 1. Integrity vectors in JS (CRC32-C & XXH32)
  _expect(crc32c(Uint8List(0)) == 0x00000000, 'crc32c empty');
  _expect(
    crc32c(Uint8List.fromList(utf8.encode('123456789'))) == 0xE3069283,
    'crc32c RFC 3720',
  );
  _expect(xxh32(Uint8List(0)) == 0x02CC5D05, 'xxh32 empty');
  _expect(
    xxh32(Uint8List.fromList(utf8.encode('0123456789abcdef'))) == 0xC2C45B69,
    'xxh32 16B',
  );
  final combineA = Uint8List.fromList(utf8.encode('hello-'));
  final combineB = Uint8List.fromList(utf8.encode('walpack-js-combine'));
  final combineAll = Uint8List.fromList([...combineA, ...combineB]);
  _expect(
    crc32cCombine(crc32c(combineA), crc32c(combineB), combineB.length) ==
        crc32c(combineAll),
    'crc32cCombine JS parity',
  );
  final signedWriter = BinaryWriter();
  const signedSamples = [
    -9007199254740991,
    -4294967296,
    -1,
    0,
    9007199254740991,
  ];
  for (final v in signedSamples) {
    writeSafeInt64(signedWriter, v);
  }
  final signedReader = BinaryReader(signedWriter.takeBytes());
  for (final expected in signedSamples) {
    _expect(readSafeInt64(signedReader) == expected, 'safeInt64 JS $expected');
  }

  final unsignedWriter = BinaryWriter();
  const maxSafeJsUint = 9007199254740991;
  writeSafeUint64(unsignedWriter, maxSafeJsUint);
  final unsignedReader = BinaryReader(unsignedWriter.takeBytes());
  _expect(
    readSafeUint64(unsignedReader) == maxSafeJsUint,
    'safeUint64 max safe int in JS',
  );
  var uintOverflowCaught = false;
  try {
    writeSafeUint64(BinaryWriter(), maxSafeJsUint + 2);
  } on Object catch (error) {
    uintOverflowCaught = error is RangeError;
  }
  _expect(uintOverflowCaught, 'writeSafeUint64 rejects > 2^53 - 1 in JS');

  var uintReadOverflowCaught = false;
  try {
    readSafeUint64(
      BinaryReader(Uint8List.fromList([0, 0, 0, 0, 0, 0, 0x20, 0])),
    );
  } on WalPackCorruptException {
    uintReadOverflowCaught = true;
  }
  _expect(
    uintReadOverflowCaught,
    'readSafeUint64 rejects > 2^53 - 1 in JS',
  );

  // 2. LZ4 roundtrip (empty, RLE, structured 64 KiB, random) in JS
  final lz4 = Lz4BlockCodec();
  final rle = Uint8List.fromList(List<int>.filled(8192, 0x41));
  _expectBytesEqual(lz4.decode(lz4.encode(rle), rle.length), rle, 'lz4 RLE');

  final structured = Uint8List.fromList(
    List<int>.generate(65536, (i) => (i % 19) + 32),
  );
  _expectBytesEqual(
    lz4.decode(lz4.encode(structured), structured.length),
    structured,
    'lz4 structured',
  );

  final rng = Random(42);
  final randomBytes = Uint8List.fromList(
    List<int>.generate(4096, (_) => rng.nextInt(256)),
  );
  _expectBytesEqual(
    lz4.decode(lz4.encode(randomBytes), randomBytes.length),
    randomBytes,
    'lz4 random',
  );

  // 3. WalPack in-memory CRUD + pro_binary + compaction + FaultInjection in JS
  final inner = MemoryStorageBackend();
  final faulty = FaultInjectionBackend(inner);
  final pack = await WalPack.open(
    backend: faulty,
    options: WalPackOptions(
      appId: 'JSOK',
      codecs: CodecRegistry.core(),
      readCacheBytes: 256 * 1024,
    ),
  );

  await pack.commit((tx) {
    tx
      ..putChunkWith(
        'node/root',
        (w) {
          w
            ..writeVarString('RootFrame')
            ..writeVarUint(9007199254740991) // 2^53 - 1 JS safe integer
            ..writeFloat64(123.75);
        },
        intIndexes: const {'score': -42, 'cat': 7},
        stringIndexes: const {'tag': 'js/root'},
      )
      ..putChunk('page/repeated', structured, codecId: codecIdLz4)
      ..appendOp(opType: 1, payload: Uint8List.fromList([7, 8, 9]));
  });

  await pack.appendOp(opType: 2, payload: Uint8List.fromList([10, 11]));

  // Trigger simulated ENOSPC failure & rollback inside JS runtime
  faulty.failAfterBytesInNextWrite = 11;
  var caught = false;
  try {
    await pack.putChunk('bad', Uint8List.fromList([1, 2, 3]));
  } on InjectedFaultException {
    caught = true;
  }
  _expect(caught, 'fault injected');
  _expect(!pack.containsChunk('bad'), 'failed chunk absent');

  await pack.compact(retainOpsAfterSeq: 1);
  _expect(pack.generation == 2, 'compaction generation == 2');

  final decodedRoot = await pack.readChunkWith(
    'node/root',
    (r) => (
      name: r.readVarString(),
      bigInt: r.readVarUint(),
      numVal: r.readFloat64(),
    ),
  );
  _expect(decodedRoot != null, 'root present');
  _expect(decodedRoot!.name == 'RootFrame', 'root name');
  _expect(decodedRoot.bigInt == 9007199254740991, '53-bit varint');
  _expect(decodedRoot.numVal == 123.75, 'float64');

  final restoredPage = await pack.readChunk('page/repeated');
  _expectBytesEqual(restoredPage!, structured, 'compressed page');
  final batch = await pack.readChunks([
    'node/root',
    'page/repeated',
    'missing',
  ]);
  _expect(batch.length == 2, 'readChunks batch count');
  _expect(
    pack.keysWithPrefix('node/').length == 1,
    'keysWithPrefix in JS',
  );
  _expect(
    pack.queryIntIndex('score', min: -100, max: 0).single == 'node/root',
    'queryIntIndex in JS',
  );
  _expect(
    pack.queryStringIndex('tag', prefix: 'js/').single == 'node/root',
    'queryStringIndex in JS',
  );

  final ops = await pack.readOps();
  _expect(ops.length == 1 && ops.single.opType == 2, 'retained op');

  final report = await pack.verifyIntegrity();
  _expect(report.isValid, 'verifyIntegrity in JS: ${report.errors}');
  await pack.close();
}

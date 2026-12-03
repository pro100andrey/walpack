import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/src/format/constants.dart';
import 'package:walpack/src/format/secondary_index.dart';
import 'package:walpack/src/format/superblock.dart';
import 'package:walpack/src/format/toc.dart';
import 'package:walpack/src/format/wal_frame.dart';
import 'package:walpack/walpack.dart';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  group('Decoder mutation fuzzer (portable VM + Node)', () {
    late Uint8List seedContainer;
    late Uint8List seedSuperblock;
    late Uint8List seedToc;
    late Uint8List seedBaseIndex;
    late List<ChunkMeta> seedTocEntries;
    late Uint8List seedFrameHeader;
    late Uint8List seedFrameMeta;

    setUpAll(() async {
      final backend = MemoryStorageBackend();
      final pack = await WalPack.open(
        backend: backend,
        options: const WalPackOptions(appId: 'FUZZ'),
      );
      await pack.commit((tx) {
        tx
          ..putChunk(
            'alpha',
            _utf8('hello world ' * 40),
            intIndexes: const {'rank': 10, 'neg': -5},
            stringIndexes: const {'tag': 'prod/v2'},
          )
          ..putChunk(
            'beta',
            _utf8('second chunk payload'),
            codecId: codecIdNone,
            intIndexes: const {'rank': 20},
            stringIndexes: const {'tag': 'dev/v2'},
          )
          ..appendOp(opType: 1, payload: _utf8('op-data'));
      });
      await pack.compact();
      await pack.commit((tx) {
        tx
          ..putChunk(
            'gamma',
            _utf8('wal chunk payload'),
            intIndexes: const {'rank': 30},
            stringIndexes: const {'tag': 'wal'},
          )
          ..appendOp(opType: 2, payload: _utf8('wal-op'));
      });
      final frames = await pack.readWalFrames();
      seedContainer = backend.toBytes();
      seedSuperblock = Uint8List.sublistView(seedContainer, 0, superblockSize);
      final sb = decodeSuperblock(seedSuperblock);
      seedToc = Uint8List.sublistView(
        seedContainer,
        sb.tocOffset,
        sb.tocOffset + sb.tocLength,
      );
      seedTocEntries = decodeToc(
        seedToc,
        sb.entryCount,
        expectedTocOffset: sb.tocOffset,
      );
      seedBaseIndex = Uint8List.sublistView(
        seedContainer,
        sb.indexOffset,
        sb.indexOffset + sb.indexLength,
      );
      final f = frames.single;
      seedFrameHeader = Uint8List.sublistView(
        seedContainer,
        f.fileOffset,
        f.fileOffset + frameHeaderSize,
      );
      final indexLen = readUint32Le(
        seedContainer,
        f.fileOffset + frameHeaderSize,
      );
      seedFrameMeta = Uint8List.sublistView(
        seedContainer,
        f.fileOffset + frameHeaderSize + frameMetaPrefixSize,
        f.fileOffset + frameHeaderSize + frameMetaPrefixSize + indexLen,
      );
      await pack.close();
    });

    test(
      'decodeSuperblock only throws WalPackException on mutated/random inputs',
      () {
        final rng = Random(0x574C504B);
        for (var i = 0; i < 300; i++) {
          final buf = i < 200
              ? _mutate(seedSuperblock, rng)
              : _randomBytes(rng.nextInt(192), rng);
          try {
            decodeSuperblock(buf);
          } on WalPackException {
            // Expected.
          }
        }
      },
    );

    test(
      'decodeToc and decodeBaseIndex only throw WalPackException on mutated/random inputs',
      () {
        final rng = Random(0x574C504C);
        const limits = WalPackLimits(
          maxEntryCount: 64,
          maxTocBytes: 8192,
          maxBaseIndexBytes: 8192,
          maxKeyLength: 256,
          maxChunkRawBytes: 65536,
        );
        for (var i = 0; i < 300; i++) {
          final tocBuf = i < 200
              ? _mutate(seedToc, rng)
              : _randomBytes(rng.nextInt(256), rng);
          try {
            decodeToc(
              tocBuf,
              rng.nextInt(5),
              limits: limits,
              expectedTocOffset: 4096,
            );
          } on WalPackException {
            // Expected.
          }

          final idxBuf = i < 200
              ? _mutate(seedBaseIndex, rng)
              : _randomBytes(rng.nextInt(256), rng);
          try {
            decodeBaseIndex(
              idxBuf,
              tocEntries: seedTocEntries,
              limits: limits,
            );
          } on WalPackException {
            // Expected.
          }
        }
      },
    );

    test(
      'frame header, metadata, and LZ4 decoders never throw unexpected errors',
      () {
        final rng = Random(0x574C504D);
        final lz4 = Lz4BlockCodec();
        const limits = WalPackLimits(
          maxChunkRawBytes: 4096,
          maxFramePayloadBytes: 8192,
          maxIndexHeaderBytes: 2048,
        );

        for (var i = 0; i < 300; i++) {
          final hdr = i < 200
              ? _mutate(seedFrameHeader, rng)
              : _randomBytes(rng.nextInt(40), rng);
          tryParseFrameHeader(hdr);

          final meta = i < 200
              ? _mutate(seedFrameMeta, rng)
              : _randomBytes(rng.nextInt(192), rng);
          try {
            tryDecodeFrameMetadata(
              metaBytes: meta,
              payloadStartInFile: superblockSize + frameHeaderSize,
              payloadLen: 4096,
              frameFlags: rng.nextInt(32),
              limits: limits,
            );
          } on WalPackException {
            // Expected.
          }

          final lz4Src = _randomBytes(rng.nextInt(64), rng);
          final expectedRaw = rng.nextInt(4096);
          try {
            lz4.decode(lz4Src, expectedRaw);
          } on WalPackCodecException {
            // Expected.
          }
        }
      },
    );

    test(
      'WalPack.inMemory only throws WalPackException on fuzzed containers',
      () async {
        final rng = Random(0x574C504E);
        const opts = WalPackOptions(
          limits: WalPackLimits(
            maxEntryCount: 64,
            maxTocBytes: 8192,
            maxBaseIndexBytes: 8192,
            maxFramePayloadBytes: 65536,
            maxChunkRawBytes: 65536,
          ),
        );
        for (var i = 0; i < 150; i++) {
          final bytes = i < 100
              ? _mutate(seedContainer, rng)
              : _randomBytes(rng.nextInt(seedContainer.length + 64), rng);
          WalPack? pack;
          try {
            pack = await WalPack.inMemory(initialBytes: bytes, options: opts);
            for (final key in pack.chunkKeys.toList()) {
              try {
                await pack.readChunk(key);
              } on WalPackException {
                // Expected on bit-flipped payload.
              }
            }
            try {
              await pack.readOps();
            } on WalPackException {
              // Expected on bit-flipped op.
            }
            await pack.verifyIntegrity();
          } on WalPackException {
            // Expected.
          } finally {
            await pack?.close();
          }
        }
      },
    );
  });
}

Uint8List _randomBytes(int length, Random rng) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = rng.nextInt(256);
  }
  return out;
}

Uint8List _mutate(Uint8List source, Random rng) {
  final mode = rng.nextInt(4);
  if (mode == 0 && source.length > 1) {
    // Random truncation
    return Uint8List.fromList(source.sublist(0, rng.nextInt(source.length)));
  }
  final copy = Uint8List.fromList(source);
  if (copy.isEmpty) {
    return copy;
  }
  if (mode == 1) {
    // Flip 1..4 random bytes
    final flips = 1 + rng.nextInt(4);
    for (var i = 0; i < flips; i++) {
      copy[rng.nextInt(copy.length)] ^= 1 << rng.nextInt(8);
    }
  } else if (mode == 2 && copy.length >= 4) {
    // Overwrite a 4-byte length/CRC slot with extreme values
    final pos = rng.nextInt(copy.length - 3);
    final extreme = [0x00, 0xFF, 0x7F, 0x80][rng.nextInt(4)];
    for (var j = 0; j < 4; j++) {
      copy[pos + j] = extreme;
    }
  } else {
    // Append random trailing garbage
    final extra = _randomBytes(1 + rng.nextInt(32), rng);
    return Uint8List.fromList([...copy, ...extra]);
  }
  return copy;
}

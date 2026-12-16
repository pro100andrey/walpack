import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/src/format/constants.dart';
import 'package:walpack/src/format/safe_uint64.dart';
import 'package:walpack/src/format/superblock.dart';
import 'package:walpack/src/format/toc.dart';
import 'package:walpack/src/format/wal_frame.dart';
import 'package:walpack/walpack.dart';

void main() {
  group('Safe 64-bit integer serialization', () {
    test('preserves boundary uint64 values', () {
      final values = [
        0,
        1,
        255,
        0xFFFFFFFF,
        0x100000000,
        9007199254740991, // max safe JS int (2^53 - 1)
      ];
      final w = BinaryWriter();
      for (final v in values) {
        writeSafeUint64(w, v);
      }
      final r = BinaryReader(w.takeBytes());
      for (final expected in values) {
        expect(readSafeUint64(r), equals(expected));
      }

      final signedValues = [
        -9007199254740991,
        -4294967296,
        -1,
        0,
        1,
        4294967296,
        9007199254740991,
      ];
      final sw = BinaryWriter();
      for (final v in signedValues) {
        writeSafeInt64(sw, v);
      }
      final sr = BinaryReader(sw.takeBytes());
      for (final expected in signedValues) {
        expect(readSafeInt64(sr), equals(expected));
      }
    });
  });

  group('Superblock', () {
    test('roundtrips 128-byte header and detects corruption/mismatch', () {
      const sb = Superblock(
        formatVersion: walPackFormatVersion,
        appId: 'PICO',
        generation: 12,
        tocOffset: 4096,
        tocLength: 512,
        tocCrc32: 0xAABBCCDD,
        walStartOffset: 4608,
        baseSeq: 999,
        entryCount: 15,
        containerId: WalPackId(1, 2),
        snapshotId: WalPackId(3, 4),
      );

      final encoded = encodeSuperblock(sb);
      expect(encoded.length, superblockSize);

      final decoded = decodeSuperblock(encoded);
      expect(decoded.formatVersion, sb.formatVersion);
      expect(decoded.compatFlags, sb.compatFlags);
      expect(decoded.appId, 'PICO');
      expect(decoded.indexLength, 0);
      expect(decoded.indexCrc32, 0);
      expect(decoded.hasBaseIndex, isFalse);
      expect(decoded.generation, 12);
      expect(decoded.tocOffset, 4096);
      expect(decoded.tocLength, 512);
      expect(decoded.tocCrc32, 0xAABBCCDD);
      expect(decoded.walStartOffset, 4608);
      expect(decoded.baseSeq, 999);
      expect(decoded.entryCount, 15);
      expect(decoded.containerId, const WalPackId(1, 2));
      expect(decoded.snapshotId, const WalPackId(3, 4));

      const indexedSb = Superblock(
        formatVersion: walPackFormatVersion,
        compatFlags: superblockFlagHasBaseIndex,
        appId: 'INDX',
        indexLength: 256,
        indexCrc32: 0x11223344,
        generation: 3,
        tocOffset: 4096,
        tocLength: 512,
        tocCrc32: 0xAABBCCDD,
        walStartOffset: 4864,
        baseSeq: 120,
        entryCount: 15,
        containerId: WalPackId(10, 20),
        snapshotId: WalPackId(30, 40),
      );
      final decodedIndexed = decodeSuperblock(encodeSuperblock(indexedSb));
      expect(decodedIndexed.hasBaseIndex, isTrue);
      expect(decodedIndexed.indexCrc32, 0x11223344);
      expect(decodedIndexed.indexOffset, 4608);
      expect(decodedIndexed.indexLength, 256);

      // Legacy 0.3.0 superblock with both IDs zero decodes cleanly.
      const legacyZeroIdSb = Superblock(
        formatVersion: walPackFormatVersion,
        appId: null,
        generation: 1,
        tocOffset: superblockSize,
        tocLength: 0,
        tocCrc32: 0,
        walStartOffset: superblockSize,
        baseSeq: 0,
        entryCount: 0,
      );
      final decodedZero = decodeSuperblock(encodeSuperblock(legacyZeroIdSb));
      expect(decodedZero.containerId, WalPackId.zero);
      expect(decodedZero.snapshotId, WalPackId.zero);

      // Inconsistent half-zero identity rejected as corrupt.
      const halfZeroIdSb = Superblock(
        formatVersion: walPackFormatVersion,
        appId: null,
        generation: 1,
        tocOffset: superblockSize,
        tocLength: 0,
        tocCrc32: 0,
        walStartOffset: superblockSize,
        baseSeq: 0,
        entryCount: 0,
        snapshotId: WalPackId(1, 1),
      );
      expect(
        () => decodeSuperblock(encodeSuperblock(halfZeroIdSb)),
        throwsA(isA<WalPackCorruptException>()),
      );

      // Unsupported format version rejected.
      const futureVerSb = Superblock(
        formatVersion: walPackFormatVersion + 1,
        appId: null,
        generation: 1,
        tocOffset: superblockSize,
        tocLength: 0,
        tocCrc32: 0,
        walStartOffset: superblockSize,
        baseSeq: 0,
        entryCount: 0,
        containerId: WalPackId(1, 1),
        snapshotId: WalPackId(2, 2),
      );
      expect(
        () => decodeSuperblock(encodeSuperblock(futureVerSb)),
        throwsA(isA<WalPackUnsupportedVersionException>()),
      );

      // Corrupt CRC
      final badCrc = Uint8List.fromList(encoded)..[20] ^= 0x01;
      expect(
        () => decodeSuperblock(badCrc),
        throwsA(isA<WalPackCorruptException>()),
      );

      // Corrupt magic
      final badMagic = Uint8List.fromList(encoded)..[0] = 0x00;
      expect(
        () => decodeSuperblock(badMagic),
        throwsA(isA<WalPackCorruptException>()),
      );

      // Invalid appId length
      expect(() => encodeAppId('TOOLONG'), throwsArgumentError);
    });
  });

  group('Base TOC', () {
    test('roundtrips multiple ChunkMeta records accurately', () {
      final entries = [
        const ChunkMeta(
          key: 'meta/manifest',
          kind: chunkKindData,
          codecId: codecIdNone,
          flags: 1,
          offset: 64,
          storedLength: 128,
          rawLength: 128,
          payloadCrc32: 0x11223344,
          contentHash: ContentHash(10, 20),
          isInWal: false,
        ),
        const ChunkMeta(
          key: 'page/главная_🎨',
          kind: chunkKindBlob,
          codecId: codecIdLz4,
          flags: maxChunkFlags,
          offset: 1024,
          storedLength: 2048,
          rawLength: 16384,
          payloadCrc32: 0x99887766,
          contentHash: ContentHash(0xDEADBEEF, 0xCAFEBABE),
          isInWal: false,
        ),
      ];

      final bytes = encodeToc(entries);
      final restored = decodeToc(bytes, entries.length);
      expect(restored.length, 2);
      expect(restored[0].key, 'meta/manifest');
      expect(restored[1].key, 'page/главная_🎨');
      expect(
        restored[1].contentHash,
        const ContentHash(0xDEADBEEF, 0xCAFEBABE),
      );
      expect(restored[1].rawLength, 16384);
    });
  });

  group('WAL CommitFrame scatter-gather encoding', () {
    test('produces contiguous CRC-valid frame matching metadata offsets', () {
      final pool = BinaryWriterPool();
      final opBytes = Uint8List.fromList([1, 2, 3, 4, 5]);
      final blobBytes = Uint8List.fromList(
        List<int>.generate(5000, (i) => i & 0xFF),
      );

      final encoded = buildCommitFrameSegments(
        seq: 42,
        fileOffset: 64,
        ops: [
          PendingOpWrite(
            opType: 7,
            flags: 2,
            codecId: codecIdNone,
            rawLength: opBytes.length,
            payloadCrc32: crc32c(opBytes),
            storedBytes: opBytes,
          ),
        ],
        puts: [
          PendingChunkPut(
            key: 'asset/blob1',
            kind: chunkKindBlob,
            codecId: codecIdNone,
            flags: 0,
            rawLength: blobBytes.length,
            payloadCrc32: crc32c(blobBytes),
            contentHash: ContentHash.compute(blobBytes),
            storedBytes: blobBytes,
          ),
        ],
        deletes: const ['old/chunk'],
        writerPool: pool,
      );

      final flat = Uint8List(encoded.totalBytes);
      var pos = 0;
      for (final seg in encoded.segments) {
        flat.setRange(pos, pos + seg.length, seg);
        pos += seg.length;
      }
      expect(pos, encoded.totalBytes);

      final header = tryParseFrameHeader(
        Uint8List.sublistView(flat, 0, frameHeaderSize),
      );
      expect(header, isNotNull);
      expect(header!.seq, 42);

      final trailerCrc = tryReadTrailerPayloadCrc(
        Uint8List.sublistView(flat, flat.length - frameTrailerSize),
      );
      final computedPayloadCrc = crc32c(
        flat,
        frameHeaderSize,
        frameHeaderSize + header.payloadLen,
      );
      expect(trailerCrc, equals(computedPayloadCrc));

      // Verify offsets in ChunkMeta and WalOpMeta match the raw byte slices.
      final opMeta = encoded.frame.ops.single;
      final opLocalOffset = opMeta.fileOffset - 64;
      expect(
        Uint8List.sublistView(
          flat,
          opLocalOffset,
          opLocalOffset + opMeta.storedLength,
        ),
        equals(opBytes),
      );

      final chunkMeta = encoded.frame.putChunks.single;
      final chunkLocalOffset = chunkMeta.offset - 64;
      expect(
        Uint8List.sublistView(
          flat,
          chunkLocalOffset,
          chunkLocalOffset + chunkMeta.storedLength,
        ),
        equals(blobBytes),
      );
    });

    test(
      'buildSingleOpFrameBytes matches buildCommitFrameSegments bit-for-bit',
      () {
        final pool = BinaryWriterPool();

        Uint8List flatten(EncodedCommitFrame frame) {
          final out = Uint8List(frame.totalBytes);
          var pos = 0;
          for (final seg in frame.segments) {
            out.setRange(pos, pos + seg.length, seg);
            pos += seg.length;
          }
          return out;
        }

        for (final size in [0, 64, 4096, 8192]) {
          final payload = Uint8List.fromList(
            List<int>.generate(size, (i) => (i * 13 + 7) & 0xFF),
          );
          final fast = buildSingleOpFrameBytes(
            seq: 9,
            fileOffset: 128,
            opType: 33,
            flags: 2,
            codecId: codecIdNone,
            rawLength: payload.length,
            storedBytes: payload,
            writerPool: pool,
          );
          final generic = buildCommitFrameSegments(
            seq: 9,
            fileOffset: 128,
            ops: [
              PendingOpWrite(
                opType: 33,
                flags: 2,
                codecId: codecIdNone,
                rawLength: payload.length,
                payloadCrc32: crc32c(payload),
                storedBytes: payload,
              ),
            ],
            puts: const [],
            deletes: const [],
            writerPool: pool,
          );

          expect(
            flatten(fast),
            equals(flatten(generic)),
            reason: 'size=$size',
          );
          expect(
            fast.frame.ops.single.fileOffset,
            generic.frame.ops.single.fileOffset,
          );
        }
      },
    );

    test(
      'verifyIntegrity rejects inconsistent superblock entryCount/TOC flags',
      () async {
        Future<WalPack> openWithSuperblock(Superblock sb) async {
          final mem = MemoryStorageBackend();
          await mem.writeSegmentsAt(0, [encodeSuperblock(sb)]);
          return WalPack.open(
            backend: mem,
            options: const WalPackOptions(readOnly: true),
          );
        }

        // Open normally with clean empty container then swap superblock bytes
        // directly isn't needed if verifyIntegrity accepts an inconsistent
        // superblock; test via a small raw backend holding invalid headers:
        final baseIdxBytes = Uint8List.fromList([0, 0]);
        final memEmptyWithIdx = MemoryStorageBackend();
        final badSb1 = Superblock(
          formatVersion: walPackFormatVersion,
          compatFlags: superblockFlagHasBaseIndex,
          appId: null,
          indexLength: baseIdxBytes.length,
          indexCrc32: crc32c(baseIdxBytes),
          generation: 1,
          tocOffset: superblockSize,
          tocLength: 0,
          tocCrc32: 0,
          walStartOffset: superblockSize + baseIdxBytes.length,
          baseSeq: 0,
          entryCount: 0,
          containerId: const WalPackId(1, 1),
          snapshotId: const WalPackId(2, 2),
        );
        await memEmptyWithIdx.writeSegmentsAt(0, [
          encodeSuperblock(badSb1),
          baseIdxBytes,
        ]);
        await expectLater(
          () => openWithSuperblock(badSb1),
          throwsA(isA<WalPackCorruptException>()),
        );

        // Verify directly via a container mutated cleanly? No: WalPack.open
        // validates on load; let's mutate an open MemoryStorageBackend
        // right before verifyIntegrity!
        final backend = MemoryStorageBackend();
        final pack = await WalPack.open(backend: backend);
        const badSb2 = Superblock(
          formatVersion: walPackFormatVersion,
          appId: null,
          generation: 1,
          tocOffset: superblockSize,
          tocLength: 0,
          tocCrc32: 0,
          walStartOffset: superblockSize,
          baseSeq: 0,
          entryCount: 1,
          containerId: WalPackId(1, 1),
          snapshotId: WalPackId(2, 2),
        );
        await backend.writeSegmentsAt(0, [encodeSuperblock(badSb2)]);
        final report2 = await pack.verifyIntegrity();
        expect(report2.isValid, isFalse);
        expect(
          report2.errors.any((e) => e.contains('Zero tocLength')),
          isTrue,
        );

        await backend.writeSegmentsAt(0, [
          encodeSuperblock(badSb1),
          baseIdxBytes,
        ]);
        final report1 = await pack.verifyIntegrity();
        expect(report1.isValid, isFalse);
        expect(
          report1.errors.any((e) => e.contains('empty entryCount')),
          isTrue,
        );
        await pack.close();
      },
    );
  });
}

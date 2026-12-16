import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:walpack/src/format/superblock.dart';
import 'package:walpack/src/format/toc.dart';
import 'package:walpack/walpack.dart';

Uint8List _utf8(String s) => Uint8List.fromList(utf8.encode(s));

/// Wraps a raw LZ4 compressed block into a standard LZ4 Frame (spec v1.6) so
/// `/usr/bin/lz4 -d` can validate and decompress it directly.
Uint8List _wrapLz4BlockInFrame(Uint8List blockBytes, {required bool isRaw}) {
  final w = BinaryWriter(initialBufferSize: blockBytes.length + 15);
  // Frame magic: 0x184D2204 LE
  final hdrCrc = (xxh32(Uint8List.fromList([0x60, 0x70])) >> 8) & 0xFF;
  w
    ..writeUint32(0x184D2204, .little)
    ..writeUint8(0x60) // FLG: version=01, B.Indep=1, no checksums/size
    ..writeUint8(0x70) // BD: max block size = 4 MiB
    ..writeUint8(hdrCrc);

  if (blockBytes.isNotEmpty) {
    final sizeField = isRaw
        ? (blockBytes.length | 0x80000000)
        : blockBytes.length;
    w
      ..writeUint32(sizeField, .little)
      ..writeBytes(blockBytes);
  }
  w.writeUint32(0, .little); // EndMark
  return w.takeBytes();
}

Uint8List _decodeSingleBlockLz4Frame(
  Uint8List frame,
  int expectedRawLength,
  Lz4BlockCodec codec,
) {
  final r = BinaryReader(frame);
  expect(r.readUint32(.little), 0x184D2204);
  final flg = r.readUint8();
  r.readUint8(); // BD
  if ((flg & 0x08) != 0) {
    r.skip(8);
  }
  if ((flg & 0x01) != 0) {
    r.skip(4);
  }
  r.readUint8(); // HC

  final sizeField = r.readUint32(.little);
  if (sizeField == 0) {
    return Uint8List(0);
  }
  final isUncompressed = (sizeField & 0x80000000) != 0;
  final storedLen = sizeField & 0x7FFFFFFF;
  final block = r.readBytes(storedLen);
  if ((flg & 0x10) != 0) {
    r.skip(4);
  }
  expect(r.readUint32(.little), 0); // EndMark
  if (isUncompressed) {
    return Uint8List.fromList(block);
  }
  return codec.decode(block, expectedRawLength);
}

void main() {
  String? findLz4Executable() {
    for (final candidate in ['lz4', if (!Platform.isWindows) '/usr/bin/lz4']) {
      try {
        final res = Process.runSync(candidate, const ['--version']);
        if (res.exitCode == 0) {
          return candidate;
        }
      } on ProcessException {
        // Try next candidate.
      }
    }
    return null;
  }

  final lz4Executable = findLz4Executable();

  group('Two-way lz4 CLI block interoperability', () {
    final codec = Lz4BlockCodec();

    test(
      'walpack Lz4BlockCodec output decodes cleanly in lz4 -d',
      skip: lz4Executable == null ? 'lz4 CLI not installed' : null,
      () async {
        final lz4Cmd = lz4Executable!;
        final rng = Random(77);
        final samples = <Uint8List>[
          Uint8List(0),
          _utf8('A'),
          _utf8('Hello, walpack LZ4 block!'),
          Uint8List.fromList(List<int>.filled(4096, 0x5A)),
          Uint8List.fromList(
            List<int>.generate(
              65536,
              (i) => 'frame_012345|'.codeUnitAt(i % 13),
            ),
          ),
          Uint8List.fromList(
            List<int>.generate(12000, (_) => rng.nextInt(256)),
          ),
          Uint8List.fromList(
            List<int>.generate(256 * 1024, (i) => (i * 3 + (i >> 5)) & 0x1F),
          ),
        ];

        for (final raw in samples) {
          final compressed = codec.encode(raw);
          final framed = _wrapLz4BlockInFrame(compressed, isRaw: false);

          final proc = await Process.start(lz4Cmd, ['-d', '-c']);
          proc.stdin.add(framed);
          await proc.stdin.close();

          final outBuilder = BytesBuilder(copy: false);
          await for (final chunk in proc.stdout) {
            outBuilder.add(chunk);
          }
          final stderrText = await utf8.decodeStream(proc.stderr);
          final code = await proc.exitCode;

          expect(
            code,
            0,
            reason: 'lz4 -d failed on len=${raw.length}: $stderrText',
          );
          expect(
            outBuilder.takeBytes(),
            equals(raw),
            reason: 'len=${raw.length}',
          );
        }
      },
    );

    test(
      'lz4 CLI compressed blocks decode cleanly in Lz4BlockCodec',
      skip: lz4Executable == null ? 'lz4 CLI not installed' : null,
      () async {
        final lz4Cmd = lz4Executable!;
        // Sizes <= 64 KiB fit inside one -B4 (64 KiB) LZ4 frame block.
        final rng = Random(99);
        final samples = <Uint8List>[
          Uint8List(0),
          _utf8('short string'),
          Uint8List.fromList(List<int>.filled(8192, 0x33)),
          Uint8List.fromList(
            List<int>.generate(40000, (i) => (i % 27) + 40),
          ),
          Uint8List.fromList(
            List<int>.generate(16384, (_) => rng.nextInt(256)),
          ),
        ];

        for (final raw in samples) {
          final proc = await Process.start(
            lz4Cmd,
            ['-B4', '--no-frame-crc', '-c'],
          );
          proc.stdin.add(raw);
          await proc.stdin.close();

          final frameBytes = BytesBuilder(copy: false);
          await for (final chunk in proc.stdout) {
            frameBytes.add(chunk);
          }
          final stderrText = await utf8.decodeStream(proc.stderr);
          final code = await proc.exitCode;
          expect(code, 0, reason: 'lz4 encode failed: $stderrText');

          final decoded = _decodeSingleBlockLz4Frame(
            frameBytes.takeBytes(),
            raw.length,
            codec,
          );
          expect(decoded, equals(raw), reason: 'len=${raw.length}');
        }
      },
    );
  });

  group('WalPackLimits & Security Bounds', () {
    test(
      'rejects oversized keys and payloads on CommitBuilder & appendOp',
      () async {
        final pack = await WalPack.inMemory(
          options: const WalPackOptions(
            limits: WalPackLimits(
              maxKeyLength: 16,
              maxChunkRawBytes: 64,
            ),
          ),
        );

        expect(
          () => pack.putChunk('k' * 17, _utf8('ok')),
          throwsArgumentError,
        );
        expect(
          () => pack.deleteChunk('k' * 17),
          throwsArgumentError,
        );
        expect(
          () => pack.putChunk('ok', Uint8List(65)),
          throwsArgumentError,
        );
        expect(
          () => pack.appendOp(opType: 1, payload: Uint8List(65)),
          throwsArgumentError,
        );
        await pack.close();
      },
    );

    test(
      'rejects hostile Base TOC entryCount, tocBytes, duplicates, OOB',
      () async {
        final backend = MemoryStorageBackend();
        final pack = await WalPack.open(backend: backend);
        await pack.putChunk('a', _utf8('alpha'));
        await pack.compact();
        final cleanBytes = backend.toBytes();
        await pack.close();

        // 1. maxTocBytes exceeded on open
        await expectLater(
          () => WalPack.inMemory(
            initialBytes: cleanBytes,
            options: const WalPackOptions(
              limits: WalPackLimits(maxTocBytes: 4),
            ),
          ),
          throwsA(isA<WalPackCorruptException>()),
        );

        // 2. maxEntryCount exceeded on open
        await expectLater(
          () => WalPack.inMemory(
            initialBytes: cleanBytes,
            options: const WalPackOptions(
              limits: WalPackLimits(maxEntryCount: 0),
            ),
          ),
          throwsA(isA<WalPackCorruptException>()),
        );

        // 3. Duplicate key in Base TOC rejected
        final dupMeta = ChunkMeta(
          key: 'dup',
          kind: chunkKindData,
          codecId: codecIdNone,
          flags: 0,
          offset: 64,
          storedLength: 5,
          rawLength: 5,
          payloadCrc32: crc32c(_utf8('hello')),
          contentHash: ContentHash.compute(_utf8('hello')),
          isInWal: false,
        );
        final dupToc = encodeToc([dupMeta, dupMeta]);
        expect(
          () => decodeToc(dupToc, 2, expectedTocOffset: 72),
          throwsA(isA<WalPackCorruptException>()),
        );

        // 4. Out-of-bounds chunk range in Base TOC rejected
        const oobMeta = ChunkMeta(
          key: 'oob',
          kind: chunkKindData,
          codecId: codecIdNone,
          flags: 0,
          offset: 64,
          storedLength: 100,
          rawLength: 100,
          payloadCrc32: 0,
          contentHash: ContentHash.zero,
          isInWal: false,
        );
        final oobToc = encodeToc([oobMeta]);
        expect(
          () => decodeToc(oobToc, 1, expectedTocOffset: 80),
          throwsA(isA<WalPackCorruptException>()),
        );

        // 5. Lowered maxChunkRawBytes blocks reading an existing larger chunk
        await expectLater(
          () async {
            final restricted = await WalPack.inMemory(
              initialBytes: cleanBytes,
              options: const WalPackOptions(
                limits: WalPackLimits(maxChunkRawBytes: 3),
              ),
            );
            try {
              await restricted.readChunk('a');
            } finally {
              await restricted.close();
            }
          },
          throwsA(isA<WalPackCorruptException>()),
        );

        // 6. Oversized tocLength in Superblock triggers corrupt error.
        final badSb = encodeSuperblock(
          const Superblock(
            formatVersion: walPackFormatVersion,
            appId: null,
            generation: 1,
            tocOffset: 64,
            tocLength: 1024,
            tocCrc32: 0,
            walStartOffset: 1088,
            baseSeq: 0,
            entryCount: 1,
            containerId: WalPackId(1, 1),
            snapshotId: WalPackId(2, 2),
          ),
        );
        await expectLater(
          () => WalPack.inMemory(
            initialBytes: Uint8List.fromList([...badSb, ...Uint8List(1024)]),
            options: const WalPackOptions(
              limits: WalPackLimits(maxTocBytes: 512),
            ),
          ),
          throwsA(isA<WalPackCorruptException>()),
        );
      },
    );
  });

  group('Diagnostic toString formatting', () {
    test('formats result, stats, verification, and metadata cleanly', () async {
      final pack = await WalPack.inMemory();
      final noop = await pack.commit((tx) {});
      expect(noop.toString(), contains('CommitNoOp'));

      final res = await pack.appendOp(opType: 7, payload: _utf8('delta'));
      expect(res.toString(), contains('CommitCommitted'));
      expect(res.toString(), isNot(contains('Instance of')));

      await pack.putChunk('doc', _utf8('body'));
      expect(pack.chunkMeta('doc').toString(), contains('ChunkMeta'));
      expect(pack.stats.toString(), contains('WalPackStats'));

      final frames = await pack.readWalFrames();
      expect(frames.first.toString(), contains('WalFrame'));
      final ops = await pack.readOps();
      expect(ops.first.toString(), contains('WalOp'));

      final report = await pack.verifyIntegrity();
      expect(report.toString(), contains('WalPackVerification'));

      const conflict = CommitConflict(
        expectedSeq: 1,
        actualSeq: 2,
        missingFrames: [],
        wasCompacted: false,
      );
      expect(conflict.toString(), contains('CommitConflict'));
      expect(const SyncUpToDate(seq: 2).toString(), contains('SyncUpToDate'));
      expect(
        const SyncAppended(fromSeq: 1, toSeq: 2, frames: []).toString(),
        contains('SyncAppended'),
      );
      expect(
        const SyncCompacted(generation: 2, seq: 2).toString(),
        contains('SyncCompacted'),
      );
      expect(
        const WalPackLimits.standard().toString(),
        contains('WalPackLimits'),
      );
      await pack.close();
    });
  });
}

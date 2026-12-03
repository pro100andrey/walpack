import 'dart:typed_data';

import '../backend/storage_backend.dart';
import '../codec/chunk_codec.dart';
import '../format/constants.dart';
import '../format/limits.dart';
import '../format/secondary_index.dart';
import '../format/superblock.dart';
import '../format/toc.dart';
import '../format/wal_frame.dart';
import '../integrity/crc32c.dart';
import 'chunk_reader.dart';
import 'container_loader.dart';
import 'options.dart';
import 'wal_scanner.dart';

/// Performs a full structural, CRC32-C, and codec verification of the on-disk
/// container in [backend], reconstructing the live chunk map from disk
/// (`Base TOC + WAL frames`) instead of trusting stale in-memory state.
Future<WalPackVerification> verifyContainerIntegrity({
  required StorageBackend backend,
  required CodecRegistry codecs,
  required WalPackLimits limits,
  required String? expectedAppId,
}) async {
  final errors = <String>[];
  var verifiedChunks = 0;
  var verifiedWalFrames = 0;

  final fileLength = await backend.length();
  if (fileLength < superblockSize) {
    errors.add(
      'File shorter than superblock: $fileLength < $superblockSize',
    );
    return WalPackVerification(
      isValid: false,
      verifiedChunks: 0,
      verifiedWalFrames: 0,
      errors: List<String>.unmodifiable(errors),
    );
  }

  final Superblock sb;
  try {
    final sbBytes = await backend.readAt(0, superblockSize);
    sb = decodeSuperblock(sbBytes);
    if (expectedAppId != null && sb.appId != expectedAppId) {
      errors.add(
        'App ID mismatch: expected "$expectedAppId", found "${sb.appId}"',
      );
    }
  } on Object catch (error) {
    errors.add('Superblock check failed: $error');
    return WalPackVerification(
      isValid: false,
      verifiedChunks: 0,
      verifiedWalFrames: 0,
      errors: List<String>.unmodifiable(errors),
    );
  }

  final diskChunks = <String, ChunkMeta>{};
  var scannedFrames = const <WalFrame>[];

  final sbError = validateSuperblockAgainstLimits(
    sb: sb,
    fileLength: fileLength,
    limits: limits,
  );
  if (sbError != null) {
    errors.add(sbError);
  } else {
    if (sb.entryCount > 0) {
      try {
        final readLen = sb.tocLength + (sb.hasBaseIndex ? sb.indexLength : 0);
        final sectionBytes = await backend.readAt(sb.tocOffset, readLen);
        final tocBytes = sb.hasBaseIndex
            ? Uint8List.sublistView(sectionBytes, 0, sb.tocLength)
            : sectionBytes;
        List<ChunkMeta>? tocEntries;
        if (crc32c(tocBytes) != sb.tocCrc32) {
          errors.add('Base TOC CRC32-C mismatch');
        } else {
          tocEntries = decodeToc(
            tocBytes,
            sb.entryCount,
            limits: limits,
            expectedTocOffset: sb.tocOffset,
          );
          for (final meta in tocEntries) {
            diskChunks[meta.key] = meta;
          }
        }
        if (sb.hasBaseIndex) {
          final idxBytes = Uint8List.sublistView(
            sectionBytes,
            sb.tocLength,
            sb.tocLength + sb.indexLength,
          );
          if (crc32c(idxBytes) != sb.indexCrc32) {
            errors.add('Base Index CRC32-C mismatch');
          } else if (tocEntries != null) {
            decodeBaseIndex(
              idxBytes,
              tocEntries: tocEntries,
              limits: limits,
            );
          }
        }
      } on Object catch (error) {
        errors.add('Base TOC/Index verification failed: $error');
      }
    }

    try {
      final scan = await scanWalTail(
        backend: backend,
        startOffset: sb.walStartOffset,
        fileLength: fileLength,
        expectedStartSeq: sb.baseSeq + 1,
        verifyAllPayloads: true,
        limits: limits,
      );
      scannedFrames = scan.frames;
      verifiedWalFrames = scan.frames.length;
      if (scan.corruption case final corruption?) {
        errors.add(corruption);
      }
      if (scan.hadTornTail) {
        errors.add(
          'Unrecovered or corrupt WAL tail of ${scan.tornBytes} bytes '
          'at offset ${scan.validEndOffset}',
        );
      }
      for (final frame in scan.frames) {
        for (final key in frame.deletedKeys) {
          diskChunks.remove(key);
        }
        for (final put in frame.putChunks) {
          diskChunks[put.key] = put;
        }
      }
    } on Object catch (error) {
      errors.add('WAL scan failed: $error');
    }
  }

  for (final meta in diskChunks.values) {
    try {
      if (meta.offset + meta.storedLength > fileLength) {
        errors.add(
          'Chunk "${meta.key}" range [${meta.offset}, '
          '${meta.offset + meta.storedLength}) exceeds file length $fileLength',
        );
        continue;
      }
      final raw = await readAndDecodeChunk(
        backend: backend,
        codecs: codecs,
        limits: limits,
        verifyChecksumOnRead: true,
        meta: meta,
        forceVerifyChecksum: true,
      );
      if (raw.length != meta.rawLength) {
        errors.add(
          'Chunk "${meta.key}" decoded length ${raw.length} != '
          '${meta.rawLength}',
        );
        continue;
      }
      verifiedChunks++;
    } on Object catch (error) {
      errors.add('Chunk "${meta.key}" verification failed: $error');
    }
  }

  for (final frame in scannedFrames) {
    for (final opMeta in frame.ops) {
      try {
        if (opMeta.fileOffset + opMeta.storedLength > fileLength) {
          errors.add(
            'WAL op in seq ${frame.seq} exceeds file length $fileLength',
          );
          continue;
        }
        final stored = opMeta.storedLength == 0
            ? Uint8List(0)
            : await backend.readAt(opMeta.fileOffset, opMeta.storedLength);
        final computed = crc32c(stored);
        if (computed != opMeta.payloadCrc32) {
          errors.add(
            'WAL op in seq ${frame.seq} CRC32-C mismatch: '
            'stored=0x${opMeta.payloadCrc32.toRadixString(16)}, '
            'computed=0x${computed.toRadixString(16)}',
          );
          continue;
        }
        final raw = codecs
            .require(opMeta.codecId)
            .decode(stored, opMeta.rawLength);
        if (raw.length != opMeta.rawLength) {
          errors.add(
            'WAL op in seq ${frame.seq} decoded length ${raw.length} != '
            '${opMeta.rawLength}',
          );
        }
      } on Object catch (error) {
        errors.add('WAL op in seq ${frame.seq} verification failed: $error');
      }
    }
  }

  return WalPackVerification(
    isValid: errors.isEmpty,
    verifiedChunks: verifiedChunks,
    verifiedWalFrames: verifiedWalFrames,
    errors: List<String>.unmodifiable(errors),
  );
}

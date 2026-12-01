import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../backend/storage_backend.dart';
import '../format/constants.dart';
import '../format/limits.dart';
import '../format/wal_frame.dart';
import '../integrity/crc32c.dart';

/// Result of scanning the Append-Only WAL tail from a given offset.
@immutable
final class WalScanResult {
  /// Creates a [WalScanResult].
  const WalScanResult({
    required this.frames,
    required this.validEndOffset,
    required this.hadTornTail,
    required this.tornBytes,
  });

  /// Ordered, verified WAL frames scanned starting at `startOffset`.
  final List<WalFrame> frames;

  /// Byte offset immediately following the last valid frame (`startOffset` if
  /// no frames were found).
  final int validEndOffset;

  /// `true` if trailing incomplete or corrupt frame bytes were encountered.
  final bool hadTornTail;

  /// Exact number of unverified/incomplete bytes past [validEndOffset].
  final int tornBytes;
}

/// Scans WAL `CommitFrame` records in [backend] from [startOffset] up to
/// [fileLength], validating sequence numbers starting at [expectedStartSeq].
///
/// Small frames (`<= 64 KiB`) are read and CRC-verified in a single I/O call.
/// Larger frames read their header, index metadata, and trailer directly
/// (skipping multi-MB inline blobs on cold open), while ALWAYS streaming full
/// `payloadCrc32` verification for the final tail frame or when
/// [verifyAllPayloads] is `true`.
Future<WalScanResult> scanWalTail({
  required StorageBackend backend,
  required int startOffset,
  required int fileLength,
  required int expectedStartSeq,
  bool verifyAllPayloads = false,
  WalPackLimits limits = const WalPackLimits.standard(),
}) async {
  final frames = <WalFrame>[];
  var cursor = startOffset;
  var expectedSeq = expectedStartSeq;

  while (cursor < fileLength) {
    final remaining = fileLength - cursor;
    if (remaining < frameHeaderSize + frameTrailerSize) {
      return WalScanResult(
        frames: frames,
        validEndOffset: cursor,
        hadTornTail: true,
        tornBytes: remaining,
      );
    }

    final headerBytes = await backend.readAt(cursor, frameHeaderSize);
    final header = tryParseFrameHeader(headerBytes);
    if (header == null || header.seq != expectedSeq) {
      return WalScanResult(
        frames: frames,
        validEndOffset: cursor,
        hadTornTail: true,
        tornBytes: remaining,
      );
    }

    final payloadLen = header.payloadLen;
    if (payloadLen > limits.maxFramePayloadBytes) {
      return WalScanResult(
        frames: frames,
        validEndOffset: cursor,
        hadTornTail: true,
        tornBytes: remaining,
      );
    }
    final frameLen = frameHeaderSize + payloadLen + frameTrailerSize;
    if (cursor + frameLen > fileLength) {
      return WalScanResult(
        frames: frames,
        validEndOffset: cursor,
        hadTornTail: true,
        tornBytes: remaining,
      );
    }

    final payloadStart = cursor + frameHeaderSize;
    final DecodedFrameMetadata? meta;

    if (payloadLen <= inlineFrameReadThreshold) {
      final bodyAndTrailer = await backend.readAt(
        payloadStart,
        payloadLen + frameTrailerSize,
      );
      final trailerSlice = Uint8List.sublistView(
        bodyAndTrailer,
        payloadLen,
        payloadLen + frameTrailerSize,
      );
      final storedPayloadCrc = tryReadTrailerPayloadCrc(trailerSlice);
      if (storedPayloadCrc == null) {
        return WalScanResult(
          frames: frames,
          validEndOffset: cursor,
          hadTornTail: true,
          tornBytes: remaining,
        );
      }

      final computedPayloadCrc = crc32c(bodyAndTrailer, 0, payloadLen);
      if (computedPayloadCrc != storedPayloadCrc) {
        return WalScanResult(
          frames: frames,
          validEndOffset: cursor,
          hadTornTail: true,
          tornBytes: remaining,
        );
      }

      final indexLen = readUint32Le(bodyAndTrailer);
      if (indexLen > limits.maxIndexHeaderBytes || 4 + indexLen > payloadLen) {
        return WalScanResult(
          frames: frames,
          validEndOffset: cursor,
          hadTornTail: true,
          tornBytes: remaining,
        );
      }
      meta = tryDecodeFrameMetadata(
        metaBytes: Uint8List.sublistView(bodyAndTrailer, 4, 4 + indexLen),
        payloadStartInFile: payloadStart,
        payloadLen: payloadLen,
        frameFlags: header.flags,
        limits: limits,
      );
    } else {
      final indexLenBytes = await backend.readAt(payloadStart, 4);
      final indexLen = readUint32Le(indexLenBytes);
      if (indexLen > limits.maxIndexHeaderBytes || 4 + indexLen > payloadLen) {
        return WalScanResult(
          frames: frames,
          validEndOffset: cursor,
          hadTornTail: true,
          tornBytes: remaining,
        );
      }

      final metaBytes = await backend.readAt(payloadStart + 4, indexLen);
      final trailerBytes = await backend.readAt(
        payloadStart + payloadLen,
        frameTrailerSize,
      );
      final storedPayloadCrc = tryReadTrailerPayloadCrc(trailerBytes);
      if (storedPayloadCrc == null) {
        return WalScanResult(
          frames: frames,
          validEndOffset: cursor,
          hadTornTail: true,
          tornBytes: remaining,
        );
      }

      meta = tryDecodeFrameMetadata(
        metaBytes: metaBytes,
        payloadStartInFile: payloadStart,
        payloadLen: payloadLen,
        frameFlags: header.flags,
        limits: limits,
      );
      if (meta == null) {
        return WalScanResult(
          frames: frames,
          validEndOffset: cursor,
          hadTornTail: true,
          tornBytes: remaining,
        );
      }

      final isLastFrame = cursor + frameLen == fileLength;
      if (verifyAllPayloads || isLastFrame) {
        final ok = await _verifyLargePayloadCrc(
          backend: backend,
          payloadStart: payloadStart,
          payloadLen: payloadLen,
          expectedCrc: storedPayloadCrc,
        );
        if (!ok) {
          return WalScanResult(
            frames: frames,
            validEndOffset: cursor,
            hadTornTail: true,
            tornBytes: remaining,
          );
        }
      }
    }

    if (meta == null) {
      return WalScanResult(
        frames: frames,
        validEndOffset: cursor,
        hadTornTail: true,
        tornBytes: remaining,
      );
    }

    frames.add(
      WalFrame(
        seq: header.seq,
        fileOffset: cursor,
        frameLength: frameLen,
        ops: meta.ops,
        putChunks: meta.putChunks,
        deletedKeys: meta.deletedKeys,
        putIndexes: meta.putIndexes,
      ),
    );
    cursor += frameLen;
    expectedSeq++;
  }

  return WalScanResult(
    frames: frames,
    validEndOffset: cursor,
    hadTornTail: false,
    tornBytes: 0,
  );
}

Future<bool> _verifyLargePayloadCrc({
  required StorageBackend backend,
  required int payloadStart,
  required int payloadLen,
  required int expectedCrc,
}) async {
  var acc = crc32cInitial;
  var pos = 0;
  while (pos < payloadLen) {
    final rem = payloadLen - pos;
    final take = rem > streamingCopyBufferSize ? streamingCopyBufferSize : rem;
    final chunk = await backend.readAt(payloadStart + pos, take);
    acc = crc32cUpdate(acc, chunk);
    pos += take;
  }
  return crc32cFinalize(acc) == expectedCrc;
}

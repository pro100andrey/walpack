import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../backend/storage_backend.dart';
import '../format/constants.dart';
import '../format/limits.dart';
import '../format/wal_frame.dart';
import '../integrity/crc32c.dart';

/// Smallest possible encoded `CommitFrame` (header + empty metadata + trailer).
const int _minFrameBytes = frameHeaderSize + 4 + 3 + frameTrailerSize;

/// Window size used when searching for intact frames past a failed frame.
const int _resyncWindowBytes = 1024 * 1024;

/// Result of scanning the Append-Only WAL tail from a given offset.
@immutable
final class WalScanResult {
  /// Creates a [WalScanResult].
  const WalScanResult({
    required this.frames,
    required this.validEndOffset,
    required this.hadTornTail,
    required this.tornBytes,
    this.corruption,
  });

  /// Ordered, verified WAL frames scanned starting at `startOffset`.
  final List<WalFrame> frames;

  /// Byte offset immediately following the last valid frame (`startOffset` if
  /// no frames were found).
  final int validEndOffset;

  /// `true` if a trailing incomplete frame (an interrupted append) was found.
  ///
  /// Only bytes that cannot hide any later intact frame are classified as a
  /// torn tail, so truncating at [validEndOffset] never discards committed
  /// frames.
  final bool hadTornTail;

  /// Exact number of torn bytes past [validEndOffset] (`0` unless
  /// [hadTornTail]).
  final int tornBytes;

  /// Description of mid-WAL damage, or `null` when the WAL is healthy.
  ///
  /// Set when a frame fails validation but cannot be a torn tail: it is
  /// followed by an intact later frame, its payload CRC is valid but its
  /// metadata cannot be decoded on this platform, or it exceeds the configured
  /// limits. Bytes past [validEndOffset] MUST NOT be truncated or overwritten.
  final String? corruption;

  /// Whether [corruption] was detected.
  bool get isCorrupt => corruption != null;
}

/// Scans WAL `CommitFrame` records in [backend] from [startOffset] up to
/// [fileLength], validating sequence numbers starting at [expectedStartSeq].
///
/// Small frames (`<= 64 KiB`) are read and CRC-verified in a single I/O call.
/// Larger frames read their header, index metadata, and trailer directly
/// (skipping multi-MB inline blobs on cold open), while ALWAYS streaming full
/// `payloadCrc32` verification for the final tail frame or when
/// [verifyAllPayloads] is `true`.
///
/// A failed frame is reported as a torn tail ([WalScanResult.hadTornTail])
/// only when no intact later frame exists; otherwise the result carries
/// [WalScanResult.corruption] so callers never truncate committed data.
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
    final frameCursor = cursor;
    final frameSeq = expectedSeq;

    WalScanResult torn() => WalScanResult(
      frames: frames,
      validEndOffset: frameCursor,
      hadTornTail: true,
      tornBytes: remaining,
    );

    WalScanResult corrupt(String reason) => WalScanResult(
      frames: frames,
      validEndOffset: frameCursor,
      hadTornTail: false,
      tornBytes: 0,
      corruption:
          'Corrupt WAL frame at offset $frameCursor '
          '(expected seq $frameSeq): $reason',
    );

    // A frame that failed validation is a torn tail only if nothing intact
    // follows it; otherwise truncation would destroy committed frames.
    Future<WalScanResult> damaged(String reason, int searchFrom) async {
      final later = await _findLaterFrame(
        backend: backend,
        from: searchFrom,
        fileLength: fileLength,
        afterSeq: frameSeq,
      );
      if (later == null) {
        return torn();
      }
      return corrupt(
        '$reason; intact frame seq ${later.seq} follows at offset '
        '${later.offset}',
      );
    }

    if (remaining < frameHeaderSize + frameTrailerSize) {
      return torn();
    }

    final headerBytes = await backend.readAt(cursor, frameHeaderSize);
    final header = tryParseFrameHeader(headerBytes);
    if (header == null) {
      return damaged('invalid frame header', cursor + 1);
    }
    final headerProblem = validateFrameHeader(header);
    if (headerProblem != null) {
      return corrupt(headerProblem);
    }
    if (header.seq != expectedSeq) {
      return corrupt('intact header carries seq ${header.seq}');
    }

    final payloadLen = header.payloadLen;
    final frameLen = frameHeaderSize + payloadLen + frameTrailerSize;
    final frameEnd = cursor + frameLen;
    if (frameEnd > fileLength) {
      // Intact header whose payload never fully reached disk.
      return torn();
    }
    if (payloadLen > limits.maxFramePayloadBytes) {
      return corrupt(
        'payload length $payloadLen exceeds maxFramePayloadBytes '
        '(${limits.maxFramePayloadBytes})',
      );
    }

    final isLastFrame = frameEnd == fileLength;
    final payloadStart = cursor + frameHeaderSize;
    final DecodedFrameMetadata meta;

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
        return damaged('invalid frame trailer', frameEnd);
      }
      if (crc32c(bodyAndTrailer, 0, payloadLen) != storedPayloadCrc) {
        return damaged('payload CRC32-C mismatch', frameEnd);
      }

      // The payload is intact from here on: any failure is real corruption
      // (or an unsupported value on this platform), never a torn write.
      final indexLen = readUint32Le(bodyAndTrailer);
      if (indexLen > limits.maxIndexHeaderBytes) {
        return corrupt(
          'indexLen $indexLen exceeds maxIndexHeaderBytes '
          '(${limits.maxIndexHeaderBytes})',
        );
      }
      if (4 + indexLen > payloadLen) {
        return corrupt('indexLen $indexLen exceeds payload length');
      }
      final decoded = tryDecodeFrameMetadata(
        metaBytes: Uint8List.sublistView(bodyAndTrailer, 4, 4 + indexLen),
        payloadStartInFile: payloadStart,
        payloadLen: payloadLen,
        frameFlags: header.flags,
        limits: limits,
      );
      if (decoded == null) {
        return corrupt(
          'metadata cannot be decoded with the current limits/platform',
        );
      }
      meta = decoded;
    } else {
      final trailerBytes = await backend.readAt(
        payloadStart + payloadLen,
        frameTrailerSize,
      );
      final storedPayloadCrc = tryReadTrailerPayloadCrc(trailerBytes);
      if (storedPayloadCrc == null) {
        return damaged('invalid frame trailer', frameEnd);
      }

      Future<bool> payloadIntact() => _verifyLargePayloadCrc(
        backend: backend,
        payloadStart: payloadStart,
        payloadLen: payloadLen,
        expectedCrc: storedPayloadCrc,
      );

      // Distinguishes a damaged frame from an intact-but-invalid one.
      Future<WalScanResult> invalid(String reason) async {
        if (await payloadIntact()) {
          return corrupt(reason);
        }
        return damaged('payload CRC32-C mismatch', frameEnd);
      }

      final indexLen = readUint32Le(await backend.readAt(payloadStart, 4));
      if (indexLen > limits.maxIndexHeaderBytes) {
        return invalid(
          'indexLen $indexLen exceeds maxIndexHeaderBytes '
          '(${limits.maxIndexHeaderBytes})',
        );
      }
      if (4 + indexLen > payloadLen) {
        return invalid('indexLen $indexLen exceeds payload length');
      }

      final metaBytes = await backend.readAt(payloadStart + 4, indexLen);
      final decoded = tryDecodeFrameMetadata(
        metaBytes: metaBytes,
        payloadStartInFile: payloadStart,
        payloadLen: payloadLen,
        frameFlags: header.flags,
        limits: limits,
      );
      if (decoded == null) {
        return invalid(
          'metadata cannot be decoded with the current limits/platform',
        );
      }
      if ((verifyAllPayloads || isLastFrame) && !await payloadIntact()) {
        return damaged('payload CRC32-C mismatch', frameEnd);
      }
      meta = decoded;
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
    cursor = frameEnd;
    expectedSeq++;
  }

  return WalScanResult(
    frames: frames,
    validEndOffset: cursor,
    hadTornTail: false,
    tornBytes: 0,
  );
}

/// Searches `[from, fileLength)` for an intact frame header (magic + header
/// CRC) whose sequence number plausibly follows [afterSeq].
///
/// Only runs on the failure path. Sequence numbers are bounded by how many
/// minimal frames fit in the remaining bytes, which filters out frame-like
/// byte patterns embedded in chunk payloads.
Future<({int offset, int seq})?> _findLaterFrame({
  required StorageBackend backend,
  required int from,
  required int fileLength,
  required int afterSeq,
}) async {
  final maxSeq = afterSeq + 1 + (fileLength - from) ~/ _minFrameBytes;
  var windowStart = from;
  while (windowStart + frameHeaderSize <= fileLength) {
    final rem = fileLength - windowStart;
    final take = rem > _resyncWindowBytes ? _resyncWindowBytes : rem;
    final window = await backend.readAt(windowStart, take);
    final lastMagicStart = take - 4;
    for (var i = 0; i <= lastMagicStart; i++) {
      if (window[i] != walHeaderMagic0 ||
          window[i + 1] != walHeaderMagic1 ||
          window[i + 2] != walHeaderMagic2 ||
          window[i + 3] != walHeaderMagic3) {
        continue;
      }
      final offset = windowStart + i;
      if (offset + frameHeaderSize > fileLength) {
        return null;
      }
      final headerBytes = i + frameHeaderSize <= take
          ? Uint8List.sublistView(window, i, i + frameHeaderSize)
          : await backend.readAt(offset, frameHeaderSize);
      final header = tryParseFrameHeader(headerBytes);
      if (header != null &&
          validateFrameHeader(header) == null &&
          header.seq > afterSeq &&
          header.seq <= maxSeq) {
        return (offset: offset, seq: header.seq);
      }
    }
    if (take < _resyncWindowBytes) {
      break;
    }
    // Overlap by 3 bytes so a magic split across windows is still found.
    windowStart += take - 3;
  }
  return null;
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

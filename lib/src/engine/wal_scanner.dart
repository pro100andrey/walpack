import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../backend/storage_backend.dart';
import '../errors.dart';
import '../format/constants.dart';
import '../format/limits.dart';
import '../format/wal_frame.dart';
import '../integrity/crc32c.dart';

/// Smallest possible encoded `txBatch` `CommitFrame` (header + `[indexLen,
/// metaCrc32]` + 3-byte empty metadata + trailer).
const int _minFrameBytes =
    frameHeaderSize + frameMetaPrefixSize + 3 + frameTrailerSize;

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
    this.sealedTornSeq,
    this.corruption,
  });

  /// Ordered, verified WAL frames scanned starting at `startOffset`.
  final List<WalFrame> frames;

  /// Byte offset immediately following the last valid frame (`startOffset` if
  /// no frames were found).
  final int validEndOffset;

  /// `true` if a trailing incomplete frame (or a trailing `COMT`-sealed frame
  /// with a payload/metadata CRC mismatch and no subsequent intact frame) was
  /// found.
  final bool hadTornTail;

  /// Exact number of torn bytes past [validEndOffset] (`0` unless
  /// [hadTornTail]).
  final int tornBytes;

  /// Non-null when [hadTornTail] was caused by a trailing `COMT`-sealed frame
  /// failing CRC32-C validation (which may be either out-of-order power-loss
  /// writeback or bit-rot). Writable opens quarantine these bytes into
  /// `<path>.torn.<seq>` before truncating so data is never silently lost.
  final int? sealedTornSeq;

  /// Description of WAL damage, or `null` when the WAL is healthy.
  ///
  /// Set when a frame fails validation and must not be truncated: a sealed
  /// (`COMT`) frame with a CRC mismatch, a failing frame followed by an intact
  /// later frame, an intact header with unexpected `seq`, invalid metadata, or
  /// a frame exceeding configured limits.
  final String? corruption;

  /// Whether [corruption] was detected.
  bool get isCorrupt => corruption != null;
}

/// Scans WAL `CommitFrame` records in [backend] from [startOffset] up to
/// [fileLength], validating sequence numbers starting at [expectedStartSeq].
///
/// Small frames (`<= 64 KiB`) are read and CRC-verified in a single I/O call.
/// Larger frames read and CRC-verify their header, metadata section
/// (`metaCrc32`), and trailer directly (skipping multi-MB inline blobs on cold
/// open), while ALWAYS streaming full `payloadCrc32` verification for the final
/// tail frame or when [verifyAllPayloads] is `true`.
///
/// Throws [WalPackUnsupportedException] when encountering a CRC-valid frame
/// requiring an unsupported frame type, incompatible flag, chunk system flag,
/// or 64-bit integer outside the platform's representable range.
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
    Future<WalScanResult> damaged(
      String reason,
      int searchFrom, {
      bool sealed = false,
    }) async {
      final later = await _findLaterFrame(
        backend: backend,
        from: searchFrom,
        fileLength: fileLength,
        afterSeq: frameSeq,
      );
      if (later == null) {
        return WalScanResult(
          frames: frames,
          validEndOffset: frameCursor,
          hadTornTail: true,
          tornBytes: remaining,
          sealedTornSeq: sealed ? frameSeq : null,
        );
      }
      final laterLabel = later.seqExceedsPlatformRange
          ? '>2^53'
          : '${later.seq}';
      return corrupt(
        '$reason; intact frame seq $laterLabel follows at offset '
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

    final unsupportedReason = unsupportedFrameHeaderReason(header);
    if (unsupportedReason != null) {
      throw WalPackUnsupportedException(
        'WAL frame at offset $frameCursor: $unsupportedReason',
      );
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
    final isSkippable = (header.frameType & frameTypeSkippableBit) != 0;

    if (isSkippable) {
      final int framePayloadCrc;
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
          return damaged(
            'payload CRC32-C mismatch in sealed skippable frame',
            frameEnd,
            sealed: true,
          );
        }
        framePayloadCrc = storedPayloadCrc;
      } else {
        final trailerBytes = await backend.readAt(
          payloadStart + payloadLen,
          frameTrailerSize,
        );
        final storedPayloadCrc = tryReadTrailerPayloadCrc(trailerBytes);
        if (storedPayloadCrc == null) {
          return damaged('invalid frame trailer', frameEnd);
        }
        if ((verifyAllPayloads || isLastFrame) &&
            !await _verifyLargePayloadCrc(
              backend: backend,
              payloadStart: payloadStart,
              payloadLen: payloadLen,
              expectedCrc: storedPayloadCrc,
            )) {
          return damaged(
            'payload CRC32-C mismatch in sealed skippable frame',
            frameEnd,
            sealed: true,
          );
        }
        framePayloadCrc = storedPayloadCrc;
      }

      frames.add(
        WalFrame(
          seq: header.seq,
          fileOffset: cursor,
          frameLength: frameLen,
          ops: const [],
          putChunks: const [],
          deletedKeys: const [],
          payloadCrc32: framePayloadCrc,
        ),
      );
      cursor = frameEnd;
      expectedSeq++;
      continue;
    }

    final DecodedFrameMetadata meta;
    final int framePayloadCrc;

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
        // Header CRC and COMT commit trailer are both intact, yet payload CRC
        // failed. If another frame follows, this is mid-WAL corruption; if at
        // EOF, it may be out-of-order power-loss writeback or bit-rot, so heal
        // it while flagging `sealedTornSeq` for sidecar quarantine.
        return damaged(
          'payload CRC32-C mismatch in sealed frame',
          frameEnd,
          sealed: true,
        );
      }
      framePayloadCrc = storedPayloadCrc;

      final indexLen = readUint32Le(bodyAndTrailer);
      final storedMetaCrc = readUint32Le(bodyAndTrailer, 4);
      if (indexLen > limits.maxIndexHeaderBytes) {
        return corrupt(
          'indexLen $indexLen exceeds maxIndexHeaderBytes '
          '(${limits.maxIndexHeaderBytes})',
        );
      }
      if (frameMetaPrefixSize + indexLen > payloadLen) {
        return corrupt('indexLen $indexLen exceeds payload length');
      }
      final metaSlice = Uint8List.sublistView(
        bodyAndTrailer,
        frameMetaPrefixSize,
        frameMetaPrefixSize + indexLen,
      );
      if (crc32c(metaSlice) != storedMetaCrc) {
        return damaged(
          'metadata CRC32-C mismatch in sealed frame',
          frameEnd,
          sealed: true,
        );
      }
      final decoded = tryDecodeFrameMetadata(
        metaBytes: metaSlice,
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
      framePayloadCrc = storedPayloadCrc;

      final prefix = await backend.readAt(payloadStart, frameMetaPrefixSize);
      final indexLen = readUint32Le(prefix);
      final storedMetaCrc = readUint32Le(prefix, 4);
      if (indexLen > limits.maxIndexHeaderBytes) {
        return corrupt(
          'indexLen $indexLen exceeds maxIndexHeaderBytes '
          '(${limits.maxIndexHeaderBytes})',
        );
      }
      if (frameMetaPrefixSize + indexLen > payloadLen) {
        return corrupt('indexLen $indexLen exceeds payload length');
      }

      final metaBytes = await backend.readAt(
        payloadStart + frameMetaPrefixSize,
        indexLen,
      );
      if (crc32c(metaBytes) != storedMetaCrc) {
        return damaged(
          'metadata CRC32-C mismatch in sealed frame',
          frameEnd,
          sealed: true,
        );
      }
      final decoded = tryDecodeFrameMetadata(
        metaBytes: metaBytes,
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
      if ((verifyAllPayloads || isLastFrame) &&
          !await _verifyLargePayloadCrc(
            backend: backend,
            payloadStart: payloadStart,
            payloadLen: payloadLen,
            expectedCrc: storedPayloadCrc,
          )) {
        return damaged(
          'payload CRC32-C mismatch in sealed frame',
          frameEnd,
          sealed: true,
        );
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
        payloadCrc32: framePayloadCrc,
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
Future<({int offset, int seq, bool seqExceedsPlatformRange})?> _findLaterFrame({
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
      if (header != null) {
        // Count intact headers of future/unsupported frame types and flags too
        // so an older reader never truncates newer-version frames.
        final validTxLen =
            header.frameType != frameTypeTxBatch ||
            header.payloadLen >= frameMetaPrefixSize;
        final plausibleSeq =
            header.seqExceedsPlatformRange ||
            (header.seq > afterSeq && header.seq <= maxSeq);
        if (validTxLen && plausibleSeq) {
          return (
            offset: offset,
            seq: header.seq,
            seqExceedsPlatformRange: header.seqExceedsPlatformRange,
          );
        }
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

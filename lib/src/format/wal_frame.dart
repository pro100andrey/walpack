import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pro_binary/pro_binary.dart';

import '../errors.dart';
import '../integrity/content_hash.dart';
import '../integrity/crc32c.dart';
import 'constants.dart';
import 'limits.dart';
import 'safe_uint64.dart';
import 'secondary_index.dart';
import 'toc.dart';

/// A decoded WAL operation record with its sequence number and uncompressed
/// [payload].
@immutable
final class WalOp {
  /// Creates a [WalOp].
  const WalOp({
    required this.seq,
    required this.opType,
    required this.flags,
    required this.payload,
  });

  /// Sequence number of the transaction frame that emitted this operation.
  final int seq;

  /// Application-defined 16-bit operation type code.
  final int opType;

  /// Application-defined 8-bit operation flags.
  final int flags;

  /// Uncompressed operation payload bytes.
  final Uint8List payload;

  @override
  String toString() =>
      'WalOp(seq: $seq, opType: $opType, flags: $flags, '
      'bytes: ${payload.length})';
}

/// Metadata index entry for an operation stored inside a WAL [WalFrame].
@immutable
final class WalOpMeta {
  /// Creates a [WalOpMeta].
  const WalOpMeta({
    required this.opType,
    required this.codecId,
    required this.flags,
    required this.storedLength,
    required this.rawLength,
    required this.fileOffset,
  });

  /// Application-defined 16-bit operation type code.
  final int opType;

  /// Codec identifier used to compress this operation's payload.
  final int codecId;

  /// Application-defined 8-bit operation flags.
  final int flags;

  /// Byte length stored inside the WAL frame.
  final int storedLength;

  /// Original uncompressed byte length.
  final int rawLength;

  /// Absolute file offset where this operation's stored bytes begin.
  final int fileOffset;
}

/// Parsed summary of a single verified WAL `CommitFrame`.
@immutable
final class WalFrame {
  /// Creates a [WalFrame].
  const WalFrame({
    required this.seq,
    required this.fileOffset,
    required this.frameLength,
    required this.ops,
    required this.putChunks,
    required this.deletedKeys,
    this.putIndexes = const {},
  });

  /// Strictly monotonic transaction sequence number.
  final int seq;

  /// Absolute file offset where this frame's 24-byte header begins.
  final int fileOffset;

  /// Total byte length of this frame (`24 + payloadLen + 8`).
  final int frameLength;

  /// Operations recorded inside this frame (empty if none).
  final List<WalOpMeta> ops;

  /// Chunks written or overwritten by this frame (empty if none).
  final List<ChunkMeta> putChunks;

  /// Chunk keys deleted by this frame (empty if none).
  final List<String> deletedKeys;

  /// Secondary index updates attached to puts in this frame keyed by chunk key.
  final Map<String, ChunkIndexData> putIndexes;

  @override
  String toString() =>
      'WalFrame(seq: $seq, frameLength: $frameLength, ops: ${ops.length}, '
      'puts: ${putChunks.length}, deletes: ${deletedKeys.length})';
}

/// Encoded operation payload queued for writing inside a commit frame.
@immutable
final class PendingOpWrite {
  /// Creates a [PendingOpWrite].
  const PendingOpWrite({
    required this.opType,
    required this.flags,
    required this.codecId,
    required this.rawLength,
    required this.storedBytes,
  });

  /// Application-defined 16-bit operation type code.
  final int opType;

  /// Application-defined 8-bit operation flags.
  final int flags;

  /// Codec identifier of [storedBytes].
  final int codecId;

  /// Uncompressed length of the operation payload.
  final int rawLength;

  /// Encoded bytes ready for scatter-gather writing.
  final Uint8List storedBytes;
}

/// Encoded chunk put queued for writing inside a commit frame.
@immutable
final class PendingChunkPut {
  /// Creates a [PendingChunkPut].
  const PendingChunkPut({
    required this.key,
    required this.kind,
    required this.codecId,
    required this.flags,
    required this.rawLength,
    required this.payloadCrc32,
    required this.contentHash,
    required this.storedBytes,
    this.indexData = ChunkIndexData.empty,
  });

  /// Chunk key.
  final String key;

  /// Application-defined 8-bit chunk kind.
  final int kind;

  /// Codec identifier of [storedBytes].
  final int codecId;

  /// Application-defined 16-bit chunk flags.
  final int flags;

  /// Original uncompressed length.
  final int rawLength;

  /// CRC32-C checksum of [storedBytes].
  final int payloadCrc32;

  /// 64-bit content fingerprint of uncompressed bytes.
  final ContentHash contentHash;

  /// Encoded bytes ready for scatter-gather writing.
  final Uint8List storedBytes;

  /// Secondary index values attached to this chunk put.
  final ChunkIndexData indexData;
}

/// Encoded commit frame scatter-gather output plus parsed [frame] index entry.
@immutable
final class EncodedCommitFrame {
  /// Creates an [EncodedCommitFrame].
  const EncodedCommitFrame({
    required this.segments,
    required this.totalBytes,
    required this.frame,
  });

  /// Ordered byte segments ready for vectored write (`writeView` zero-copy).
  final List<Uint8List> segments;

  /// Total byte length across [segments].
  final int totalBytes;

  /// Index representation of the written frame (with exact file offsets).
  final WalFrame frame;
}

/// Parsed 24-byte WAL frame header.
@immutable
final class ParsedFrameHeader {
  /// Creates a [ParsedFrameHeader].
  const ParsedFrameHeader({
    required this.frameType,
    required this.flags,
    required this.itemCount,
    required this.seq,
    required this.payloadLen,
  });

  /// Frame type byte (`1` = `txBatch`).
  final int frameType;

  /// Frame flags bitmask.
  final int flags;

  /// Clamped total item count (`ops + puts + deletes`).
  final int itemCount;

  /// Transaction sequence number.
  final int seq;

  /// Byte length of the frame payload (between header and 8-byte trailer).
  final int payloadLen;
}

/// Decoded metadata section inside a WAL frame payload.
@immutable
final class DecodedFrameMetadata {
  /// Creates a [DecodedFrameMetadata].
  const DecodedFrameMetadata({
    required this.ops,
    required this.putChunks,
    required this.deletedKeys,
    this.putIndexes = const {},
  });

  /// Indexed operations with absolute file offsets.
  final List<WalOpMeta> ops;

  /// Indexed chunk puts with absolute file offsets (`isInWal: true`).
  final List<ChunkMeta> putChunks;

  /// Deleted chunk keys.
  final List<String> deletedKeys;

  /// Secondary index attributes keyed by chunk key.
  final Map<String, ChunkIndexData> putIndexes;
}

/// Largest `payloadLen` representable by the u32 frame header field.
const maxEncodablePayloadLen = 0xFFFFFFFF;

/// Throws [ArgumentError] if a frame with [indexLen] metadata bytes and a
/// total [payloadLen] would be rejected by a scanner using [limits].
///
/// Enforced before any byte is written so a commit can never be acknowledged
/// and then discarded on the next open.
void checkFrameLimits({
  required int indexLen,
  required int payloadLen,
  required WalPackLimits limits,
}) {
  if (indexLen > limits.maxIndexHeaderBytes) {
    throw ArgumentError(
      'Commit metadata ($indexLen bytes) exceeds maxIndexHeaderBytes '
      '(${limits.maxIndexHeaderBytes}); split the transaction',
    );
  }
  if (payloadLen > limits.maxFramePayloadBytes ||
      payloadLen > maxEncodablePayloadLen) {
    throw ArgumentError(
      'Commit payload ($payloadLen bytes) exceeds maxFramePayloadBytes '
      '(${limits.maxFramePayloadBytes}); split the transaction',
    );
  }
}

/// Builds a scatter-gather `CommitFrame` for [fileOffset] with zero copying of
/// large [ops] or [puts] payloads.
EncodedCommitFrame buildCommitFrameSegments({
  required int seq,
  required int fileOffset,
  required List<PendingOpWrite> ops,
  required List<PendingChunkPut> puts,
  required List<String> deletes,
  required BinaryWriterPool writerPool,
  WalPackLimits limits = const WalPackLimits.standard(),
}) {
  final metaWriter = writerPool.acquireInstance(
    256 + ops.length * 16 + puts.length * 48 + deletes.length * 24,
  );
  final frameWriter = writerPool.acquireInstance(256);

  try {
    final opOffsetPositions = List<int>.filled(ops.length, 0);
    final putOffsetPositions = List<int>.filled(puts.length, 0);

    metaWriter.writeVarUint(ops.length);
    for (var i = 0; i < ops.length; i++) {
      final op = ops[i];
      metaWriter
        ..writeUint16(op.opType, .little)
        ..writeUint8(op.codecId)
        ..writeUint8(op.flags)
        ..writeUint32(op.storedBytes.length, .little)
        ..writeUint32(op.rawLength, .little);
      opOffsetPositions[i] = metaWriter.bytesWritten;
      metaWriter.writeUint32(0, .little);
    }

    metaWriter.writeVarUint(puts.length);
    for (var i = 0; i < puts.length; i++) {
      final put = puts[i];
      metaWriter
        ..writeVarString(put.key)
        ..writeUint8(put.kind)
        ..writeUint8(put.codecId)
        ..writeUint16(put.flags, .little)
        ..writeUint32(put.storedBytes.length, .little)
        ..writeUint32(put.rawLength, .little)
        ..writeUint32(put.payloadCrc32, .little)
        ..writeUint32(put.contentHash.lo, .little)
        ..writeUint32(put.contentHash.hi, .little);
      putOffsetPositions[i] = metaWriter.bytesWritten;
      metaWriter.writeUint32(0, .little);
    }

    metaWriter.writeVarUint(deletes.length);
    for (final key in deletes) {
      metaWriter.writeVarString(key);
    }

    final indexedOrdinals = <int>[];
    final putIndexes = <String, ChunkIndexData>{};
    for (var i = 0; i < puts.length; i++) {
      final put = puts[i];
      if (!put.indexData.isEmpty) {
        indexedOrdinals.add(i);
        putIndexes[put.key] = put.indexData;
      }
    }
    if (indexedOrdinals.isNotEmpty) {
      metaWriter.writeVarUint(indexedOrdinals.length);
      for (final ord in indexedOrdinals) {
        final idxData = puts[ord].indexData;
        metaWriter
          ..writeVarUint(ord)
          ..writeVarUint(idxData.intIndexes.length);
        for (final entry in idxData.intIndexes.entries) {
          metaWriter.writeVarString(entry.key);
          writeSafeInt64(metaWriter, entry.value);
        }
        metaWriter.writeVarUint(idxData.stringIndexes.length);
        for (final entry in idxData.stringIndexes.entries) {
          metaWriter
            ..writeVarString(entry.key)
            ..writeVarString(entry.value);
        }
      }
    }

    final indexLen = metaWriter.bytesWritten;
    var dataBytes = 0;
    for (final op in ops) {
      dataBytes += op.storedBytes.length;
    }
    for (final put in puts) {
      dataBytes += put.storedBytes.length;
    }
    checkFrameLimits(
      indexLen: indexLen,
      payloadLen: 4 + indexLen + dataBytes,
      limits: limits,
    );
    final dataStartRel = 4 + indexLen;
    var runningDataRel = dataStartRel;

    final payloadStartInFile = fileOffset + frameHeaderSize;
    final opMetas = <WalOpMeta>[];
    for (var i = 0; i < ops.length; i++) {
      final op = ops[i];
      backpatchUint32Le(metaWriter, opOffsetPositions[i], runningDataRel);
      opMetas.add(
        WalOpMeta(
          opType: op.opType,
          codecId: op.codecId,
          flags: op.flags,
          storedLength: op.storedBytes.length,
          rawLength: op.rawLength,
          fileOffset: payloadStartInFile + runningDataRel,
        ),
      );
      runningDataRel += op.storedBytes.length;
    }

    final putMetas = <ChunkMeta>[];
    for (var i = 0; i < puts.length; i++) {
      final put = puts[i];
      backpatchUint32Le(metaWriter, putOffsetPositions[i], runningDataRel);
      putMetas.add(
        ChunkMeta(
          key: put.key,
          kind: put.kind,
          codecId: put.codecId,
          flags: put.flags,
          offset: payloadStartInFile + runningDataRel,
          storedLength: put.storedBytes.length,
          rawLength: put.rawLength,
          payloadCrc32: put.payloadCrc32,
          contentHash: put.contentHash,
          isInWal: true,
        ),
      );
      runningDataRel += put.storedBytes.length;
    }

    final metaBytes = metaWriter.takeBytes(copy: true);
    final payloadLen = runningDataRel;

    var flags = 0;
    if (ops.isNotEmpty) {
      flags |= frameFlagHasOps;
    }
    if (puts.isNotEmpty) {
      flags |= frameFlagHasPuts;
    }
    if (deletes.isNotEmpty) {
      flags |= frameFlagHasDeletes;
    }
    if (indexedOrdinals.isNotEmpty) {
      flags |= frameFlagHasIndexes;
    }
    final totalItems = ops.length + puts.length + deletes.length;
    final clampedItems = totalItems > 65535 ? 65535 : totalItems;

    // Assemble FrameHeader (bytes 0..20) + headerCrc32 + indexLen prefix.
    frameWriter
      ..writeUint8(walHeaderMagic0)
      ..writeUint8(walHeaderMagic1)
      ..writeUint8(walHeaderMagic2)
      ..writeUint8(walHeaderMagic3)
      ..writeUint8(frameTypeTxBatch)
      ..writeUint8(flags)
      ..writeUint16(clampedItems, .little);
    writeSafeUint64(frameWriter, seq);
    frameWriter.writeUint32(payloadLen, .little);

    final headerCrc = crc32c(frameWriter.toBytes(), 0, 20);
    frameWriter
      ..writeUint32(headerCrc, .little)
      ..writeUint32(indexLen, .little);

    // Compute incremental CRC32-C over the payload without copying blobs.
    final indexLenBytes = Uint8List.sublistView(
      frameWriter.toBytes(),
      frameHeaderSize,
      frameHeaderSize + 4,
    );
    var crcAcc = crc32cUpdate(crc32cInitial, indexLenBytes);
    crcAcc = crc32cUpdate(crcAcc, metaBytes);

    frameWriter.writeView(metaBytes);
    for (final op in ops) {
      if (op.storedBytes.isNotEmpty) {
        crcAcc = crc32cUpdate(crcAcc, op.storedBytes);
        frameWriter.writeView(op.storedBytes);
      }
    }
    for (final put in puts) {
      if (put.storedBytes.isNotEmpty) {
        crcAcc =
            crc32cCombine(
              crc32cFinalize(crcAcc),
              put.payloadCrc32,
              put.storedBytes.length,
            ) ^
            0xFFFFFFFF;
        frameWriter.writeView(put.storedBytes);
      }
    }

    final payloadCrc32 = crc32cFinalize(crcAcc);
    frameWriter
      ..writeUint32(payloadCrc32, .little)
      ..writeUint8(walTrailerMagic0)
      ..writeUint8(walTrailerMagic1)
      ..writeUint8(walTrailerMagic2)
      ..writeUint8(walTrailerMagic3);

    final totalFrameBytes = frameHeaderSize + payloadLen + frameTrailerSize;
    final segments = frameWriter.takeChunks();

    return EncodedCommitFrame(
      segments: segments,
      totalBytes: totalFrameBytes,
      frame: WalFrame(
        seq: seq,
        fileOffset: fileOffset,
        frameLength: totalFrameBytes,
        ops: List<WalOpMeta>.unmodifiable(opMetas),
        putChunks: List<ChunkMeta>.unmodifiable(putMetas),
        deletedKeys: List<String>.unmodifiable(deletes),
        putIndexes: putIndexes.isEmpty
            ? const {}
            : Map<String, ChunkIndexData>.unmodifiable(putIndexes),
      ),
    );
  } finally {
    writerPool
      ..releaseInstance(metaWriter)
      ..releaseInstance(frameWriter);
  }
}

/// Fast-path encoder for a transaction containing a single WAL operation and no
/// chunk puts or deletes.
///
/// Emits the exact same `WLPK` v1 wire bytes as [buildCommitFrameSegments], but
/// uses a single pooled `BinaryWriter` without allocating builder maps/sets or
/// temporary index lists.
EncodedCommitFrame buildSingleOpFrameBytes({
  required int seq,
  required int fileOffset,
  required int opType,
  required int flags,
  required int codecId,
  required int rawLength,
  required Uint8List storedBytes,
  required BinaryWriterPool writerPool,
  WalPackLimits limits = const WalPackLimits.standard(),
}) {
  const indexLen = 19;
  const dataRelOffset = 4 + indexLen;
  final storedLen = storedBytes.length;
  final payloadLen = dataRelOffset + storedLen;
  checkFrameLimits(indexLen: indexLen, payloadLen: payloadLen, limits: limits);
  final totalFrameBytes = frameHeaderSize + payloadLen + frameTrailerSize;
  final useCopy = storedLen <= 4096;
  final writer = writerPool.acquireInstance(
    useCopy ? totalFrameBytes : frameHeaderSize + dataRelOffset + 16,
  );

  try {
    writer
      ..writeUint8(walHeaderMagic0)
      ..writeUint8(walHeaderMagic1)
      ..writeUint8(walHeaderMagic2)
      ..writeUint8(walHeaderMagic3)
      ..writeUint8(frameTypeTxBatch)
      ..writeUint8(frameFlagHasOps)
      ..writeUint16(1, .little);
    writeSafeUint64(writer, seq);
    writer.writeUint32(payloadLen, .little);

    final headerCrc = crc32c(writer.toBytes(), 0, 20);
    writer
      ..writeUint32(headerCrc, .little)
      ..writeUint32(indexLen, .little)
      ..writeUint8(1)
      ..writeUint16(opType, .little)
      ..writeUint8(codecId)
      ..writeUint8(flags)
      ..writeUint32(storedLen, .little)
      ..writeUint32(rawLength, .little)
      ..writeUint32(dataRelOffset, .little)
      ..writeUint8(0)
      ..writeUint8(0);

    final List<Uint8List> segments;
    if (useCopy) {
      if (storedLen > 0) {
        writer.writeBytes(storedBytes);
      }
      final payloadCrc = crc32c(
        writer.toBytes(),
        frameHeaderSize,
        frameHeaderSize + payloadLen,
      );
      writer
        ..writeUint32(payloadCrc, .little)
        ..writeUint8(walTrailerMagic0)
        ..writeUint8(walTrailerMagic1)
        ..writeUint8(walTrailerMagic2)
        ..writeUint8(walTrailerMagic3);
      segments = <Uint8List>[writer.takeBytes(copy: true)];
    } else {
      final metaView = Uint8List.sublistView(
        writer.toBytes(),
        frameHeaderSize,
        frameHeaderSize + dataRelOffset,
      );
      var crcAcc = crc32cUpdate(crc32cInitial, metaView);
      crcAcc = crc32cUpdate(crcAcc, storedBytes);
      final payloadCrc = crc32cFinalize(crcAcc);

      writer
        ..writeView(storedBytes)
        ..writeUint32(payloadCrc, .little)
        ..writeUint8(walTrailerMagic0)
        ..writeUint8(walTrailerMagic1)
        ..writeUint8(walTrailerMagic2)
        ..writeUint8(walTrailerMagic3);
      segments = writer.takeChunks();
    }

    final opMeta = WalOpMeta(
      opType: opType,
      codecId: codecId,
      flags: flags,
      storedLength: storedLen,
      rawLength: rawLength,
      fileOffset: fileOffset + frameHeaderSize + dataRelOffset,
    );

    return EncodedCommitFrame(
      segments: segments,
      totalBytes: totalFrameBytes,
      frame: WalFrame(
        seq: seq,
        fileOffset: fileOffset,
        frameLength: totalFrameBytes,
        ops: List<WalOpMeta>.unmodifiable([opMeta]),
        putChunks: const [],
        deletedKeys: const [],
      ),
    );
  } finally {
    writerPool.releaseInstance(writer);
  }
}

/// Validates and decodes a 24-byte WAL frame header.
///
/// Returns `null` if the header magic or CRC32-C fail validation (allowing WAL
/// scanning to distinguish torn/incomplete tails). Structural fields of an
/// intact header (frame type, flags, `payloadLen`, `seq`) are validated by
/// [validateFrameHeader] so unsupported frames are never mistaken for torn
/// writes.
ParsedFrameHeader? tryParseFrameHeader(Uint8List bytes) {
  if (bytes.length < frameHeaderSize) {
    return null;
  }

  if (bytes[0] != walHeaderMagic0 ||
      bytes[1] != walHeaderMagic1 ||
      bytes[2] != walHeaderMagic2 ||
      bytes[3] != walHeaderMagic3) {
    return null;
  }

  // Validate the header CRC before decoding any field so garbage bytes can
  // never trip platform-specific range checks (e.g. 53-bit `seq` on JS).
  final r = BinaryReader(bytes);
  if (r.getUint32(20, .little) != crc32c(bytes, 0, 20)) {
    return null;
  }

  r.skip(4);
  final frameType = r.readUint8();
  final flags = r.readUint8();
  final itemCount = r.readUint16(.little);
  int seq;
  try {
    seq = readSafeUint64(r);
  } on WalPackCorruptException {
    // CRC-valid but unrepresentable on this platform (JS 53-bit): report it
    // as an intact-but-invalid header so it is never mistaken for a torn tail.
    seq = -1;
  }
  final payloadLen = r.readUint32(.little);

  return ParsedFrameHeader(
    frameType: frameType,
    flags: flags,
    itemCount: itemCount,
    seq: seq,
    payloadLen: payloadLen,
  );
}

/// Returns a description of why an intact (CRC-valid) [header] is not a
/// supported `txBatch` frame, or `null` if it is valid.
String? validateFrameHeader(ParsedFrameHeader header) {
  if (header.frameType != frameTypeTxBatch) {
    return 'unsupported frame type ${header.frameType}';
  }
  if ((header.flags & ~frameFlagsKnownMask) != 0) {
    return 'unknown frame flags 0x${header.flags.toRadixString(16)}';
  }
  if (header.payloadLen < 4) {
    return 'payload length ${header.payloadLen} < 4';
  }
  if (header.seq < 1) {
    return header.seq == -1
        ? 'seq not representable on this platform'
        : 'invalid seq ${header.seq}';
  }
  return null;
}

/// Validates the 8-byte WAL frame trailer magic (`COMT`) and returns its stored
/// `payloadCrc32`, or `null` if the magic bytes do not match.
int? tryReadTrailerPayloadCrc(Uint8List trailerBytes) {
  if (trailerBytes.length < frameTrailerSize) {
    return null;
  }
  if (trailerBytes[4] != walTrailerMagic0 ||
      trailerBytes[5] != walTrailerMagic1 ||
      trailerBytes[6] != walTrailerMagic2 ||
      trailerBytes[7] != walTrailerMagic3) {
    return null;
  }
  final r = BinaryReader(trailerBytes);
  return r.readUint32(.little);
}

/// Decodes the Metadata Section ([metaBytes], length `indexLen`) of a frame
/// whose payload starts at [payloadStartInFile] with total length [payloadLen].
///
/// Returns `null` if any metadata record violates [limits], is malformed, or
/// its relative offsets point outside `[4 + metaBytes.length .. payloadLen]`.
DecodedFrameMetadata? tryDecodeFrameMetadata({
  required Uint8List metaBytes,
  required int payloadStartInFile,
  required int payloadLen,
  int frameFlags = 0,
  WalPackLimits limits = const WalPackLimits.standard(),
}) {
  final dataStartRel = 4 + metaBytes.length;
  if (dataStartRel > payloadLen) {
    return null;
  }

  final r = BinaryReader(metaBytes);
  try {
    final opCount = r.readVarUint();
    if (opCount < 0 || opCount > r.availableBytes) {
      return null;
    }
    final ops = <WalOpMeta>[];
    for (var i = 0; i < opCount; i++) {
      final opType = r.readUint16(.little);
      final codecId = r.readUint8();
      final flags = r.readUint8();
      final storedLen = r.readUint32(.little);
      final rawLen = r.readUint32(.little);
      final relOffset = r.readUint32(.little);
      if (rawLen > limits.maxChunkRawBytes ||
          relOffset < dataStartRel ||
          relOffset + storedLen > payloadLen) {
        return null;
      }
      ops.add(
        WalOpMeta(
          opType: opType,
          codecId: codecId,
          flags: flags,
          storedLength: storedLen,
          rawLength: rawLen,
          fileOffset: payloadStartInFile + relOffset,
        ),
      );
    }

    final putCount = r.readVarUint();
    if (putCount < 0 || putCount > r.availableBytes) {
      return null;
    }
    final puts = <ChunkMeta>[];
    final seenPutKeys = <String>{};
    for (var i = 0; i < putCount; i++) {
      final key = readBoundedVarString(r, limits.maxKeyLength);
      final kind = r.readUint8();
      final codecId = r.readUint8();
      final flags = r.readUint16(.little);
      final storedLen = r.readUint32(.little);
      final rawLen = r.readUint32(.little);
      final payloadCrc32 = r.readUint32(.little);
      final hashLo = r.readUint32(.little);
      final hashHi = r.readUint32(.little);
      final relOffset = r.readUint32(.little);
      if (rawLen > limits.maxChunkRawBytes ||
          relOffset < dataStartRel ||
          relOffset + storedLen > payloadLen) {
        return null;
      }
      if (!seenPutKeys.add(key)) {
        return null;
      }
      puts.add(
        ChunkMeta(
          key: key,
          kind: kind,
          codecId: codecId,
          flags: flags,
          offset: payloadStartInFile + relOffset,
          storedLength: storedLen,
          rawLength: rawLen,
          payloadCrc32: payloadCrc32,
          contentHash: ContentHash(hashLo, hashHi),
          isInWal: true,
        ),
      );
    }

    final deleteCount = r.readVarUint();
    if (deleteCount < 0 || deleteCount > r.availableBytes) {
      return null;
    }
    final deletes = <String>[];
    for (var i = 0; i < deleteCount; i++) {
      deletes.add(readBoundedVarString(r, limits.maxKeyLength));
    }

    var putIndexes = const <String, ChunkIndexData>{};
    if ((frameFlags & frameFlagHasIndexes) != 0) {
      final indexedCount = r.readVarUint();
      if (indexedCount <= 0 || indexedCount > puts.length) {
        return null;
      }
      final seenOrdinals = <int>{};
      final parsedIndexes = <String, ChunkIndexData>{};
      for (var i = 0; i < indexedCount; i++) {
        final putOrd = r.readVarUint();
        if (putOrd < 0 || putOrd >= puts.length || !seenOrdinals.add(putOrd)) {
          return null;
        }
        final intCount = r.readVarUint();
        if (intCount < 0 || intCount > limits.maxEntryCount) {
          return null;
        }
        final ints = <String, int>{};
        for (var j = 0; j < intCount; j++) {
          final name = readBoundedVarString(r, limits.maxKeyLength);
          if (ints.containsKey(name)) {
            return null;
          }
          ints[name] = readSafeInt64(r);
        }
        final strCount = r.readVarUint();
        if (strCount < 0 || strCount > limits.maxEntryCount) {
          return null;
        }
        final strs = <String, String>{};
        for (var j = 0; j < strCount; j++) {
          final name = readBoundedVarString(r, limits.maxKeyLength);
          if (strs.containsKey(name)) {
            return null;
          }
          strs[name] = readBoundedVarString(
            r,
            limits.maxKeyLength,
            allowEmpty: true,
          );
        }
        final data = ChunkIndexData(
          intIndexes: Map<String, int>.unmodifiable(ints),
          stringIndexes: Map<String, String>.unmodifiable(strs),
        );
        if (!data.isEmpty) {
          parsedIndexes[puts[putOrd].key] = data;
        }
      }
      putIndexes = Map<String, ChunkIndexData>.unmodifiable(parsedIndexes);
    }

    if (r.availableBytes != 0) {
      return null;
    }

    return DecodedFrameMetadata(
      ops: List<WalOpMeta>.unmodifiable(ops),
      putChunks: List<ChunkMeta>.unmodifiable(puts),
      deletedKeys: List<String>.unmodifiable(deletes),
      putIndexes: putIndexes,
    );
  } on Object {
    return null;
  }
}

/// Validates a 4-byte LE unsigned integer slice as `indexLen`.
int readUint32Le(Uint8List bytes, [int offset = 0]) {
  if (bytes.length < offset + 4) {
    throw const WalPackCorruptException('Insufficient bytes for uint32');
  }
  return BinaryReader(bytes).getUint32(offset, .little);
}

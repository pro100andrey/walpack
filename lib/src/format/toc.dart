import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pro_binary/pro_binary.dart';

import '../errors.dart';
import '../integrity/content_hash.dart';
import 'constants.dart';
import 'limits.dart';
import 'safe_uint64.dart';

/// Immutable index metadata describing a live chunk stored in either the Base
/// Snapshot or the WAL tail.
@immutable
final class ChunkMeta {
  /// Creates a [ChunkMeta].
  const ChunkMeta({
    required this.key,
    required this.kind,
    required this.codecId,
    required this.flags,
    required this.offset,
    required this.storedLength,
    required this.rawLength,
    required this.payloadCrc32,
    required this.contentHash,
    required this.isInWal,
  });

  /// Unique string key identifying this chunk (e.g. `page/p1`, `asset/abc`).
  final String key;

  /// Application-defined 8-bit chunk kind (e.g. data vs binary blob).
  final int kind;

  /// Codec identifier used to compress [storedLength] bytes.
  final int codecId;

  /// Application-defined 16-bit chunk flags.
  final int flags;

  /// Absolute byte offset in the container file where stored bytes begin.
  final int offset;

  /// Byte length on disk after compression.
  final int storedLength;

  /// Original uncompressed byte length.
  final int rawLength;

  /// CRC32-C checksum of the stored (on-disk) bytes.
  final int payloadCrc32;

  /// 64-bit content fingerprint of the uncompressed (raw) bytes.
  final ContentHash contentHash;

  /// `true` if the current version of this chunk resides in the WAL tail rather
  /// than the Base Snapshot region.
  final bool isInWal;

  /// Returns a copy of this metadata relocated to [newOffset] inside the
  /// compacted Base Snapshot.
  ChunkMeta copyForSnapshot({required int newOffset}) => ChunkMeta(
    key: key,
    kind: kind,
    codecId: codecId,
    flags: flags,
    offset: newOffset,
    storedLength: storedLength,
    rawLength: rawLength,
    payloadCrc32: payloadCrc32,
    contentHash: contentHash,
    isInWal: false,
  );

  @override
  String toString() =>
      'ChunkMeta(key: "$key", raw: $rawLength, stored: $storedLength, '
      'codec: $codecId, offset: $offset, inWal: $isInWal)';
}

/// Encodes [entries] into the binary Base TOC section using `pro_binary`.
Uint8List encodeToc(List<ChunkMeta> entries, {BinaryWriter? writer}) {
  if (entries.isEmpty) {
    return Uint8List(0);
  }

  final w = writer ?? BinaryWriter(initialBufferSize: entries.length * 48);
  final start = w.bytesWritten;

  for (final entry in entries) {
    w
      ..writeVarString(entry.key)
      ..writeUint8(entry.kind)
      ..writeUint8(entry.codecId)
      ..writeUint16(entry.flags, .little);
    writeSafeUint64(w, entry.offset);
    w
      ..writeUint32(entry.storedLength, .little)
      ..writeUint32(entry.rawLength, .little)
      ..writeUint32(entry.payloadCrc32, .little)
      ..writeUint32(entry.contentHash.lo, .little)
      ..writeUint32(entry.contentHash.hi, .little);
  }

  final total = w.bytesWritten - start;
  final out = Uint8List(total)..setRange(0, total, w.toBytes(), start);
  if (writer == null) {
    w.reset();
  }
  return out;
}

/// Decodes [entryCount] [ChunkMeta] records from a verified Base TOC buffer.
///
/// Validates duplicate keys, [limits], and (when [expectedTocOffset] is
/// provided) verifies every chunk byte range stays strictly within
/// `[superblockSize, expectedTocOffset]`.
///
/// Throws [WalPackCorruptException] on truncated, oversized, duplicate, or
/// out-of-bounds records.
List<ChunkMeta> decodeToc(
  Uint8List bytes,
  int entryCount, {
  WalPackLimits limits = const WalPackLimits.standard(),
  int? expectedTocOffset,
}) {
  if (entryCount > limits.maxEntryCount) {
    throw WalPackCorruptException(
      'Base TOC entryCount ($entryCount) exceeds maxEntryCount '
      '(${limits.maxEntryCount})',
    );
  }
  if (entryCount == 0) {
    if (bytes.isNotEmpty) {
      throw const WalPackCorruptException(
        'Non-empty TOC bytes for zero entryCount',
      );
    }
    return const [];
  }

  final r = BinaryReader(bytes);
  final entries = <ChunkMeta>[];
  String? prevKey;
  Set<String>? seenKeys;
  try {
    for (var i = 0; i < entryCount; i++) {
      final key = readBoundedVarString(r, limits.maxKeyLength);
      if (seenKeys != null) {
        if (!seenKeys.add(key)) {
          throw WalPackCorruptException('Duplicate key "$key" in Base TOC');
        }
      } else if (prevKey != null) {
        final cmp = prevKey.compareTo(key);
        if (cmp == 0) {
          throw WalPackCorruptException('Duplicate key "$key" in Base TOC');
        }
        if (cmp > 0) {
          // Out-of-order TOC fallback: switch to Set verification once. The
          // keys read so far are strictly ascending (hence unique), but
          // [key] itself may repeat any of them, not just [prevKey].
          seenKeys = <String>{for (final e in entries) e.key};
          if (!seenKeys.add(key)) {
            throw WalPackCorruptException('Duplicate key "$key" in Base TOC');
          }
        }
      }
      prevKey = key;
      final kind = r.readUint8();
      final codecId = r.readUint8();
      final flags = r.readUint16(.little);
      if ((flags & chunkSystemFlagsMask) != 0) {
        throw WalPackUnsupportedException(
          'TOC chunk "$key" uses unsupported system flags '
          '0x${flags.toRadixString(16)}',
        );
      }
      final offset = readSafeUint64(r);
      final storedLength = r.readUint32(.little);
      final rawLength = r.readUint32(.little);
      final payloadCrc32 = r.readUint32(.little);
      final hashLo = r.readUint32(.little);
      final hashHi = r.readUint32(.little);

      if (rawLength > limits.maxChunkRawBytes) {
        throw WalPackCorruptException(
          'TOC chunk "$key" rawLength ($rawLength) exceeds maxChunkRawBytes '
          '(${limits.maxChunkRawBytes})',
        );
      }
      if (expectedTocOffset != null &&
          (offset < superblockSize ||
              storedLength > expectedTocOffset ||
              // Subtraction form cannot overflow for offsets near 2^63.
              offset > expectedTocOffset - storedLength)) {
        throw WalPackCorruptException(
          'TOC chunk "$key" range [$offset, ${offset + storedLength}) '
          'escapes snapshot bounds [$superblockSize, $expectedTocOffset)',
        );
      }

      entries.add(
        ChunkMeta(
          key: key,
          kind: kind,
          codecId: codecId,
          flags: flags,
          offset: offset,
          storedLength: storedLength,
          rawLength: rawLength,
          payloadCrc32: payloadCrc32,
          contentHash: ContentHash(hashLo, hashHi),
          isInWal: false,
        ),
      );
    }

    if (r.availableBytes != 0) {
      throw WalPackCorruptException(
        'Unexpected trailing ${r.availableBytes} bytes in Base TOC',
      );
    }
  } on WalPackException {
    rethrow;
  } on FormatException catch (error) {
    throw WalPackCorruptException('Malformed UTF-8 in Base TOC', error);
  } on Object catch (error) {
    throw WalPackCorruptException('Truncated or malformed Base TOC', error);
  }

  return entries;
}

import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pro_binary/pro_binary.dart';

import '../errors.dart';
import '../integrity/content_hash.dart';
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
/// Throws [WalPackCorruptException] on truncated or malformed records.
List<ChunkMeta> decodeToc(Uint8List bytes, int entryCount) {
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
  try {
    for (var i = 0; i < entryCount; i++) {
      final key = r.readVarString();
      final kind = r.readUint8();
      final codecId = r.readUint8();
      final flags = r.readUint16(.little);
      final offset = readSafeUint64(r);
      final storedLength = r.readUint32(.little);
      final rawLength = r.readUint32(.little);
      final payloadCrc32 = r.readUint32(.little);
      final hashLo = r.readUint32(.little);
      final hashHi = r.readUint32(.little);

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
  } on WalPackCorruptException {
    rethrow;
  } on FormatException catch (error) {
    throw WalPackCorruptException('Malformed UTF-8 in Base TOC', error);
  } on Object catch (error) {
    throw WalPackCorruptException('Truncated or malformed Base TOC', error);
  }

  return entries;
}

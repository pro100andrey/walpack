import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pro_binary/pro_binary.dart';

import '../errors.dart';
import '../integrity/crc32c.dart';
import 'constants.dart';
import 'safe_uint64.dart';

/// Decoded 64-byte header at offset `0` of every `walpack` container.
@immutable
final class Superblock {
  /// Creates a [Superblock].
  const Superblock({
    required this.formatVersion,
    required this.flags,
    required this.appId,
    required this.generation,
    required this.tocOffset,
    required this.tocLength,
    required this.tocCrc32,
    required this.walStartOffset,
    required this.baseSeq,
    required this.entryCount,
    this.indexCrc32 = 0,
  });

  /// Creates an initial empty [Superblock] for a newly initialized container.
  factory Superblock.initial({String? appId}) => Superblock(
    formatVersion: walPackFormatVersion,
    flags: 0,
    appId: appId,
    generation: 1,
    tocOffset: superblockSize,
    tocLength: 0,
    tocCrc32: 0,
    walStartOffset: superblockSize,
    baseSeq: 0,
    entryCount: 0,
  );

  /// Container binary format version.
  final int formatVersion;

  /// Header bitmask (`superblockFlagHasBaseIndex`, etc.).
  final int flags;

  /// Optional 4-character ASCII application identifier (`null` if unset).
  final String? appId;

  /// CRC32-C checksum of the Base Index section (`0` if absent).
  final int indexCrc32;

  /// Whether this compacted snapshot includes a Base Index section.
  bool get hasBaseIndex => (flags & superblockFlagHasBaseIndex) != 0;

  /// Byte offset where the optional Base Index section begins.
  int get indexOffset => tocOffset + tocLength;

  /// Byte length of the optional Base Index section (`0` if absent).
  int get indexLength => walStartOffset - indexOffset;

  /// Monotonically incremented compaction generation (`>= 1`).
  final int generation;

  /// Byte offset where the Base TOC starts (`>= 64`, 8-byte aligned).
  final int tocOffset;

  /// Byte length of the Base TOC (`0` if snapshot has no chunks).
  final int tocLength;

  /// CRC32-C checksum of the Base TOC bytes (`0` when [tocLength] is `0`).
  final int tocCrc32;

  /// Byte offset where the Append-Only WAL tail starts (`tocOffset +
  /// tocLength`, plus the Base Index length when present).
  final int walStartOffset;

  /// Highest operation sequence number compacted into this snapshot.
  final int baseSeq;

  /// Number of chunk entries stored in the Base TOC.
  final int entryCount;
}

/// Largest byte offset accepted in a superblock (`2^53 - 1`, the JS safe
/// integer bound shared by every platform).
const _maxFileOffset = 9007199254740991;

/// Validates [appId] (either `null` or a 4-character printable ASCII string)
/// and returns its 4-byte representation (`[0, 0, 0, 0]` for `null`).
Uint8List encodeAppId(String? appId) {
  if (appId == null) {
    return Uint8List(4);
  }
  if (appId.length != 4) {
    throw ArgumentError.value(
      appId,
      'appId',
      'Application ID must be exactly 4 ASCII characters',
    );
  }
  final out = Uint8List(4);
  for (var i = 0; i < 4; i++) {
    final code = appId.codeUnitAt(i);
    if (code < 0x20 || code > 0x7E) {
      throw ArgumentError.value(
        appId,
        'appId',
        'Application ID must contain printable ASCII characters',
      );
    }
    out[i] = code;
  }
  return out;
}

/// Encodes [superblock] into an exact 64-byte buffer with trailing CRC32-C.
Uint8List encodeSuperblock(Superblock superblock, {BinaryWriter? writer}) {
  final w = writer ?? BinaryWriter(initialBufferSize: superblockSize);
  final start = w.bytesWritten;
  final appBytes = encodeAppId(superblock.appId);

  w
    ..writeUint8(superblockMagic0)
    ..writeUint8(superblockMagic1)
    ..writeUint8(superblockMagic2)
    ..writeUint8(superblockMagic3)
    ..writeUint16(superblock.formatVersion, .little)
    ..writeUint16(superblock.flags, .little)
    ..writeBytes(appBytes)
    ..writeUint32(superblock.indexCrc32, .little);
  writeSafeUint64(w, superblock.generation);
  writeSafeUint64(w, superblock.tocOffset);
  w
    ..writeUint32(superblock.tocLength, .little)
    ..writeUint32(superblock.tocCrc32, .little);
  writeSafeUint64(w, superblock.walStartOffset);
  writeSafeUint64(w, superblock.baseSeq);
  w.writeUint32(superblock.entryCount, .little);

  // Compute CRC32-C over bytes [start .. start + 60).
  final headerSlice = w.toBytes();
  final crc = crc32c(headerSlice, start, start + 60);
  w.writeUint32(crc, .little);

  final out = Uint8List(superblockSize)
    ..setRange(0, superblockSize, w.toBytes(), start);
  if (writer == null) {
    w.reset();
  }
  return out;
}

/// Decodes and validates a 64-byte [bytes] superblock.
///
/// Throws [WalPackCorruptException] on invalid magic, checksum mismatch, or
/// invalid structural invariants. Throws [WalPackUnsupportedVersionException]
/// if `formatVersion > walPackFormatVersion`.
Superblock decodeSuperblock(Uint8List bytes) {
  if (bytes.length < superblockSize) {
    throw WalPackCorruptException(
      'Truncated superblock: expected $superblockSize bytes, '
      'got ${bytes.length}',
    );
  }

  final r = BinaryReader(bytes);
  final m0 = r.readUint8();
  final m1 = r.readUint8();
  final m2 = r.readUint8();
  final m3 = r.readUint8();
  if (m0 != superblockMagic0 ||
      m1 != superblockMagic1 ||
      m2 != superblockMagic2 ||
      m3 != superblockMagic3) {
    throw const WalPackCorruptException(
      'Not a walpack container (invalid superblock magic bytes)',
    );
  }

  final formatVersion = r.readUint16(.little);
  if (formatVersion == 0 || formatVersion > walPackFormatVersion) {
    throw WalPackUnsupportedVersionException(
      formatVersion,
      walPackFormatVersion,
    );
  }

  final flags = r.readUint16(.little);
  final a0 = r.readUint8();
  final a1 = r.readUint8();
  final a2 = r.readUint8();
  final a3 = r.readUint8();
  final indexCrc32 = r.readUint32(.little);
  final generation = readSafeUint64(r);
  final tocOffset = readSafeUint64(r);
  final tocLength = r.readUint32(.little);
  final tocCrc32 = r.readUint32(.little);
  final walStartOffset = readSafeUint64(r);
  final baseSeq = readSafeUint64(r);
  final entryCount = r.readUint32(.little);
  final storedCrc = r.readUint32(.little);

  final computedCrc = crc32c(bytes, 0, 60);
  if (storedCrc != computedCrc) {
    throw WalPackCorruptException(
      'Superblock CRC32-C mismatch: stored=0x${storedCrc.toRadixString(16)}, '
      'computed=0x${computedCrc.toRadixString(16)}',
    );
  }

  if ((flags & ~superblockFlagsKnownMask) != 0) {
    throw WalPackCorruptException(
      'Unknown superblock flags: 0x${flags.toRadixString(16)}',
    );
  }
  if (generation < 1) {
    throw WalPackCorruptException(
      'Invalid superblock generation: $generation',
    );
  }
  // Offsets beyond 2^53 are impossible for real files and would overflow
  // `tocOffset + tocLength` arithmetic (values >= 2^63 read as negative).
  if (tocOffset < superblockSize ||
      tocOffset > _maxFileOffset ||
      (tocOffset & 7) != 0) {
    throw WalPackCorruptException(
      'Invalid superblock tocOffset: $tocOffset',
    );
  }
  if (walStartOffset < superblockSize || walStartOffset > _maxFileOffset) {
    throw WalPackCorruptException(
      'Invalid superblock walStartOffset: $walStartOffset',
    );
  }
  if (baseSeq < 0) {
    throw WalPackCorruptException('Invalid superblock baseSeq: $baseSeq');
  }
  final hasBaseIndex = (flags & superblockFlagHasBaseIndex) != 0;
  final expectedIndexOffset = tocOffset + tocLength;
  if (!hasBaseIndex) {
    if (walStartOffset != expectedIndexOffset || indexCrc32 != 0) {
      throw WalPackCorruptException(
        'Superblock walStartOffset ($walStartOffset) != '
        'tocOffset ($tocOffset) + tocLength ($tocLength)',
      );
    }
  } else if (walStartOffset <= expectedIndexOffset) {
    throw WalPackCorruptException(
      'Superblock walStartOffset ($walStartOffset) must exceed '
      'tocOffset ($tocOffset) + tocLength ($tocLength) when Base Index present',
    );
  }

  if (entryCount == 0 && (tocLength != 0 || hasBaseIndex)) {
    throw const WalPackCorruptException(
      'Non-zero tocLength or Base Index for empty entryCount',
    );
  }
  if (entryCount > 0 && tocLength == 0) {
    throw WalPackCorruptException(
      'Zero tocLength for non-empty entryCount ($entryCount)',
    );
  }

  final String? appId;
  if (a0 == 0 && a1 == 0 && a2 == 0 && a3 == 0) {
    appId = null;
  } else {
    appId = String.fromCharCodes([a0, a1, a2, a3]);
  }

  return Superblock(
    formatVersion: formatVersion,
    flags: flags,
    appId: appId,
    indexCrc32: indexCrc32,
    generation: generation,
    tocOffset: tocOffset,
    tocLength: tocLength,
    tocCrc32: tocCrc32,
    walStartOffset: walStartOffset,
    baseSeq: baseSeq,
    entryCount: entryCount,
  );
}

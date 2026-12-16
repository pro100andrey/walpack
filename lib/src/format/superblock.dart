import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pro_binary/pro_binary.dart';

import '../errors.dart';
import '../integrity/crc32c.dart';
import '../integrity/walpack_id.dart';
import 'constants.dart';
import 'safe_uint64.dart';

/// Decoded 128-byte header at offset `0` of every `WLPK` `walpack` container.
@immutable
final class Superblock {
  /// Creates a [Superblock].
  const Superblock({
    required this.formatVersion,
    required this.appId,
    required this.generation,
    required this.tocOffset,
    required this.tocLength,
    required this.tocCrc32,
    required this.walStartOffset,
    required this.baseSeq,
    required this.entryCount,
    this.containerId = WalPackId.zero,
    this.snapshotId = WalPackId.zero,
    this.compatFlags = 0,
    this.incompatFlags = 0,
    this.indexLength = 0,
    this.indexCrc32 = 0,
  });

  /// Creates an initial empty [Superblock] for a newly initialized container.
  factory Superblock.initial({
    String? appId,
    WalPackId? containerId,
    WalPackId? snapshotId,
  }) => Superblock(
    formatVersion: walPackFormatVersion,
    appId: appId,
    generation: 1,
    tocOffset: superblockSize,
    tocLength: 0,
    tocCrc32: 0,
    walStartOffset: superblockSize,
    baseSeq: 0,
    entryCount: 0,
    containerId: containerId ?? WalPackId.random(),
    snapshotId: snapshotId ?? WalPackId.random(),
  );

  /// Container binary format version.
  final int formatVersion;

  /// Compatible header bitmask (`superblockFlagHasBaseIndex`, etc.).
  ///
  /// Older readers may safely ignore unknown bits in [compatFlags].
  final int compatFlags;

  /// Incompatible header bitmask. Any unknown bit causes readers to throw
  /// [WalPackUnsupportedException].
  final int incompatFlags;

  /// Optional 4-character ASCII application identifier (`null` if unset).
  final String? appId;

  /// Byte length of the optional Base Index section (`0` if absent).
  final int indexLength;

  /// CRC32-C checksum of the Base Index section (`0` if absent).
  final int indexCrc32;

  /// Whether this compacted snapshot includes a Base Index section.
  bool get hasBaseIndex => (compatFlags & superblockFlagHasBaseIndex) != 0;

  /// Stable 64-bit container identity preserved across `compact()`
  /// ([WalPackId.zero] only on uncompacted pre-`0.4.0` containers).
  final WalPackId containerId;

  /// Per-snapshot 64-bit identity rotated on every `compact()`
  /// ([WalPackId.zero] only on uncompacted pre-`0.4.0` containers).
  final WalPackId snapshotId;

  /// Byte offset where the optional Base Index section begins.
  int get indexOffset => tocOffset + tocLength;

  /// Monotonically incremented compaction generation (`>= 1`).
  final int generation;

  /// Byte offset where the Base TOC starts (`>= 128`, 8-byte aligned).
  final int tocOffset;

  /// Byte length of the Base TOC (`0` if snapshot has no chunks).
  final int tocLength;

  /// CRC32-C checksum of the Base TOC bytes (`0` when [tocLength] is `0`).
  final int tocCrc32;

  /// Byte offset where the Append-Only WAL tail starts (`>= tocOffset +
  /// tocLength + indexLength`).
  final int walStartOffset;

  /// Highest operation sequence number compacted into this snapshot.
  final int baseSeq;

  /// Number of chunk entries stored in the Base TOC.
  final int entryCount;
}

/// Largest byte offset accepted in a superblock (`2^53 - 1`, the JS safe
/// integer bound shared by every platform).
const int _maxFileOffset = maxJsSafeInteger;

/// Byte offset of the trailing `superblockCrc32` field inside the 128-byte
/// superblock.
const int superblockCrcOffset = superblockSize - 4;

/// Number of reserved zero bytes before `superblockCrc32` (`84..124`).
const _reservedBytes = 40;

final _zeroReserved = Uint8List(_reservedBytes);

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

/// Encodes [superblock] into an exact 128-byte buffer with trailing CRC32-C.
Uint8List encodeSuperblock(Superblock superblock, {BinaryWriter? writer}) {
  final w = writer ?? BinaryWriter();
  final start = w.bytesWritten;
  final appBytes = encodeAppId(superblock.appId);

  w
    ..writeUint8(superblockMagic0)
    ..writeUint8(superblockMagic1)
    ..writeUint8(superblockMagic2)
    ..writeUint8(superblockMagic3)
    ..writeUint16(superblock.formatVersion, .little)
    ..writeUint16(superblock.compatFlags, .little)
    ..writeUint16(superblock.incompatFlags, .little)
    ..writeUint16(0, .little)
    ..writeBytes(appBytes);
  writeSafeUint64(w, superblock.generation);
  writeSafeUint64(w, superblock.tocOffset);
  w
    ..writeUint32(superblock.tocLength, .little)
    ..writeUint32(superblock.tocCrc32, .little)
    ..writeUint32(superblock.indexLength, .little)
    ..writeUint32(superblock.indexCrc32, .little);
  writeSafeUint64(w, superblock.walStartOffset);
  writeSafeUint64(w, superblock.baseSeq);
  w
    ..writeUint32(superblock.entryCount, .little)
    ..writeUint32(superblock.containerId.lo, .little)
    ..writeUint32(superblock.containerId.hi, .little)
    ..writeUint32(superblock.snapshotId.lo, .little)
    ..writeUint32(superblock.snapshotId.hi, .little)
    ..writeBytes(_zeroReserved);

  // Compute CRC32-C over bytes [start .. start + 124).
  final headerSlice = w.toBytes();
  final crc = crc32c(headerSlice, start, start + superblockCrcOffset);
  w.writeUint32(crc, .little);

  final out = Uint8List(superblockSize)
    ..setRange(0, superblockSize, w.toBytes(), start);
  if (writer == null) {
    w.reset();
  }
  return out;
}

/// Decodes and validates a 128-byte [bytes] superblock.
///
/// Throws [WalPackCorruptException] on invalid magic, checksum mismatch, or
/// invalid structural invariants. Throws [WalPackUnsupportedVersionException]
/// if `formatVersion != walPackFormatVersion`, or
/// [WalPackUnsupportedException] if unknown incompatible flags are set.
Superblock decodeSuperblock(Uint8List bytes) {
  if (bytes.length < 6) {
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
  if (formatVersion == 0 || formatVersion != walPackFormatVersion) {
    throw WalPackUnsupportedVersionException(
      formatVersion,
      walPackFormatVersion,
    );
  }

  if (bytes.length < superblockSize) {
    throw WalPackCorruptException(
      'Truncated superblock: expected $superblockSize bytes, '
      'got ${bytes.length}',
    );
  }

  final storedCrc = r.getUint32(superblockCrcOffset, .little);
  final computedCrc = crc32c(bytes, 0, superblockCrcOffset);
  if (storedCrc != computedCrc) {
    throw WalPackCorruptException(
      'Superblock CRC32-C mismatch: stored=0x${storedCrc.toRadixString(16)}, '
      'computed=0x${computedCrc.toRadixString(16)}',
    );
  }

  final compatFlags = r.readUint16(.little);
  final incompatFlags = r.readUint16(.little);
  final reserved0 = r.readUint16(.little);
  final a0 = r.readUint8();
  final a1 = r.readUint8();
  final a2 = r.readUint8();
  final a3 = r.readUint8();
  final generation = readSafeUint64(r);
  final tocOffset = readSafeUint64(r);
  final tocLength = r.readUint32(.little);
  final tocCrc32 = r.readUint32(.little);
  final indexLength = r.readUint32(.little);
  final indexCrc32 = r.readUint32(.little);
  final walStartOffset = readSafeUint64(r);
  final baseSeq = readSafeUint64(r);
  final entryCount = r.readUint32(.little);
  final cLo = r.readUint32(.little);
  final cHi = r.readUint32(.little);
  final sLo = r.readUint32(.little);
  final sHi = r.readUint32(.little);
  final containerId = WalPackId(cLo, cHi);
  final snapshotId = WalPackId(sLo, sHi);

  if ((incompatFlags & ~superblockIncompatFlagsKnownMask) != 0) {
    throw WalPackUnsupportedException(
      'Unsupported incompatible superblock flags: '
      '0x${incompatFlags.toRadixString(16)}',
    );
  }
  if (generation < 1) {
    throw WalPackCorruptException(
      'Invalid superblock generation: $generation',
    );
  }
  if (containerId.isZero != snapshotId.isZero) {
    throw const WalPackCorruptException(
      'Inconsistent superblock identity: containerId and snapshotId must both '
      'be set or both be zero',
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

  final hasBaseIndex = (compatFlags & superblockFlagHasBaseIndex) != 0;
  final hasUnknownCompatFlags =
      (compatFlags & ~superblockCompatFlagsKnownMask) != 0;

  if (!hasUnknownCompatFlags) {
    if (reserved0 != 0) {
      throw WalPackCorruptException(
        'Non-zero reserved0 field in superblock: '
        '0x${reserved0.toRadixString(16)}',
      );
    }
    for (var i = 84; i < superblockCrcOffset; i++) {
      if (bytes[i] != 0) {
        throw WalPackCorruptException(
          'Non-zero reserved byte in superblock at offset $i: '
          '0x${bytes[i].toRadixString(16)}',
        );
      }
    }
  }

  if (entryCount == 0 && (tocLength != 0 || hasBaseIndex || indexLength != 0)) {
    throw const WalPackCorruptException(
      'Non-zero tocLength or Base Index for empty entryCount',
    );
  }
  if (entryCount > 0 && tocLength == 0) {
    throw WalPackCorruptException(
      'Zero tocLength for non-empty entryCount ($entryCount)',
    );
  }
  if (!hasBaseIndex) {
    if (indexLength != 0 || indexCrc32 != 0) {
      throw const WalPackCorruptException(
        'Non-zero Base Index length or CRC when hasBaseIndex flag is unset',
      );
    }
  } else if (indexLength == 0) {
    throw const WalPackCorruptException(
      'Zero indexLength when hasBaseIndex flag is set',
    );
  }

  final minWalStart = tocOffset + tocLength + indexLength;
  if (hasUnknownCompatFlags) {
    if (walStartOffset < minWalStart) {
      throw WalPackCorruptException(
        'Superblock walStartOffset ($walStartOffset) < '
        'tocOffset ($tocOffset) + tocLength ($tocLength) + '
        'indexLength ($indexLength)',
      );
    }
  } else if (walStartOffset != minWalStart) {
    throw WalPackCorruptException(
      'Superblock walStartOffset ($walStartOffset) != '
      'tocOffset ($tocOffset) + tocLength ($tocLength) + '
      'indexLength ($indexLength)',
    );
  }

  final String? appId;
  if (a0 == 0 && a1 == 0 && a2 == 0 && a3 == 0) {
    appId = null;
  } else {
    for (final c in [a0, a1, a2, a3]) {
      if (c < 0x20 || c > 0x7E) {
        throw const WalPackCorruptException(
          'Invalid non-printable ASCII byte in superblock appId',
        );
      }
    }
    appId = String.fromCharCodes([a0, a1, a2, a3]);
  }

  return Superblock(
    formatVersion: formatVersion,
    compatFlags: compatFlags,
    incompatFlags: incompatFlags,
    appId: appId,
    indexLength: indexLength,
    indexCrc32: indexCrc32,
    generation: generation,
    tocOffset: tocOffset,
    tocLength: tocLength,
    tocCrc32: tocCrc32,
    walStartOffset: walStartOffset,
    baseSeq: baseSeq,
    entryCount: entryCount,
    containerId: containerId,
    snapshotId: snapshotId,
  );
}

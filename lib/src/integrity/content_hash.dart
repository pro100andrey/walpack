import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'crc32c.dart';
import 'xxh32.dart';

const _xxh32SecondSeed = 0x9E3779B1;

/// Compact 64-bit content fingerprint pairing CRC32-C ([lo]) and XXH32 ([hi]).
///
/// Stored as two 32-bit unsigned integers so it stays 100% lossless across all
/// Dart targets (Native VM, WASM, and JavaScript).
@immutable
final class ContentHash {
  /// Creates a [ContentHash] from its two 32-bit unsigned components.
  const ContentHash(int lo, int hi)
    : lo = (lo & 0xFFFFFFFF) >>> 0,
      hi = (hi & 0xFFFFFFFF) >>> 0;

  /// Computes a [ContentHash] over `data[start .. end]`.
  ///
  /// When [knownCrc32c] has already been computed by the caller (e.g. during
  /// frame sealing), it is reused to avoid hashing the buffer twice.
  factory ContentHash.compute(
    Uint8List data, {
    int start = 0,
    int? end,
    int? knownCrc32c,
  }) {
    final lo = knownCrc32c ?? crc32c(data, start, end);
    final hi = xxh32(
      data,
      start: start,
      end: end,
      seed: _xxh32SecondSeed,
    );
    return ContentHash(lo, hi);
  }

  /// Sentinel all-zero hash used when content hashing is disabled or empty.
  static const zero = ContentHash(0, 0);

  /// Lower 32 bits (CRC32-C digest of raw payload bytes).
  final int lo;

  /// Upper 32 bits (seeded XXH32 digest of raw payload bytes).
  final int hi;

  /// Returns `true` if both components are zero.
  bool get isZero => lo == 0 && hi == 0;

  /// Formats this 64-bit fingerprint as a 16-character lowercase hex string.
  String toHex() =>
      hi.toRadixString(16).padLeft(8, '0') +
      lo.toRadixString(16).padLeft(8, '0');

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ContentHash && other.lo == lo && other.hi == hi;

  @override
  int get hashCode => Object.hash(lo, hi);

  @override
  String toString() => 'ContentHash(${toHex()})';
}

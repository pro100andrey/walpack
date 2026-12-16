import 'dart:math';

import 'package:meta/meta.dart';

Random? _cachedRandom;

Random _defaultRandom() {
  final existing = _cachedRandom;
  if (existing != null) {
    return existing;
  }
  try {
    return _cachedRandom = Random.secure();
  } on Object {
    return _cachedRandom = Random();
  }
}

int _nextUint32(Random rng) =>
    ((rng.nextInt(0x10000) << 16) | rng.nextInt(0x10000)) >>> 0;

/// Compact 64-bit random identity value for `WalPack` containers and compacted
/// snapshots.
///
/// Stored as two 32-bit unsigned integers ([lo] and [hi]) so it stays 100%
/// lossless across all Dart targets (Native VM, WASM, and JavaScript).
@immutable
final class WalPackId {
  /// Creates a [WalPackId] from its two 32-bit unsigned components.
  const WalPackId(int lo, int hi)
    : lo = (lo & 0xFFFFFFFF) >>> 0,
      hi = (hi & 0xFFFFFFFF) >>> 0;

  /// Generates a random non-zero [WalPackId].
  ///
  /// Uses `Random.secure()` by default (falling back to `Random()` on
  /// environments where secure random is unavailable) and guarantees
  /// `!isZero`.
  factory WalPackId.random([Random? random]) {
    final rng = random ?? _defaultRandom();
    var lo = 0;
    var hi = 0;
    while (lo == 0 && hi == 0) {
      lo = _nextUint32(rng);
      hi = _nextUint32(rng);
    }
    return WalPackId(lo, hi);
  }

  /// Sentinel all-zero identity used for uninitialized lock state or an
  /// in-flight two-phase compaction swap.
  static const zero = WalPackId(0, 0);

  /// Lower 32 unsigned bits.
  final int lo;

  /// Upper 32 unsigned bits.
  final int hi;

  /// Returns `true` if both components are zero.
  bool get isZero => lo == 0 && hi == 0;

  /// Formats this 64-bit identifier as a 16-character lowercase hex string.
  String toHex() =>
      hi.toRadixString(16).padLeft(8, '0') +
      lo.toRadixString(16).padLeft(8, '0');

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WalPackId && other.lo == lo && other.hi == hi;

  @override
  int get hashCode => Object.hash(lo, hi);

  @override
  String toString() => 'WalPackId(${toHex()})';
}

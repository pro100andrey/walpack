import 'package:meta/meta.dart';

/// Defensive bounds enforced while encoding, scanning, and decoding containers
/// to protect against malformed or adversarial inputs causing excessive memory
/// allocations.
@immutable
final class WalPackLimits {
  /// Creates custom [WalPackLimits].
  const WalPackLimits({
    this.maxTocBytes = 64 * 1024 * 1024,
    this.maxEntryCount = 1000000,
    this.maxFramePayloadBytes = 257 * 1024 * 1024,
    this.maxChunkRawBytes = 256 * 1024 * 1024,
    this.maxKeyLength = 4096,
    this.maxIndexHeaderBytes = 16 * 1024 * 1024,
    this.maxBaseIndexBytes = 64 * 1024 * 1024,
  });

  /// Default generous production limits suitable for desktop and server packs.
  const WalPackLimits.standard()
    : maxTocBytes = 64 * 1024 * 1024,
      maxEntryCount = 1000000,
      maxFramePayloadBytes = 257 * 1024 * 1024,
      maxChunkRawBytes = 256 * 1024 * 1024,
      maxKeyLength = 4096,
      maxIndexHeaderBytes = 16 * 1024 * 1024,
      maxBaseIndexBytes = 64 * 1024 * 1024;

  /// Maximum allowed byte length of the Base TOC section (default: 64 MiB).
  final int maxTocBytes;

  /// Maximum allowed chunk count inside a Base TOC (default: 1,000,000).
  final int maxEntryCount;

  /// Maximum allowed payload size of a single WAL `CommitFrame`
  /// (default: 257 MiB).
  ///
  /// The default leaves 1 MiB of headroom above [maxChunkRawBytes] for frame
  /// metadata, so a chunk or op of exactly [maxChunkRawBytes] stored
  /// uncompressed still fits in a frame. A put or op that cannot fit even
  /// alone in a frame is rejected with [ArgumentError] when it is queued.
  final int maxFramePayloadBytes;

  /// Maximum allowed uncompressed byte length for a single chunk or op
  /// (default: 256 MiB).
  final int maxChunkRawBytes;

  /// Maximum allowed chunk key length in UTF-16 code units (default: 4,096).
  final int maxKeyLength;

  /// Maximum allowed byte length of a WAL frame's metadata header section
  /// (default: 16 MiB).
  final int maxIndexHeaderBytes;

  /// Maximum allowed byte length of the compacted Base Index section
  /// (default: 64 MiB).
  final int maxBaseIndexBytes;

  @override
  String toString() =>
      'WalPackLimits(maxTocBytes: $maxTocBytes, '
      'maxEntryCount: $maxEntryCount, '
      'maxFramePayloadBytes: $maxFramePayloadBytes, '
      'maxChunkRawBytes: $maxChunkRawBytes, '
      'maxKeyLength: $maxKeyLength, '
      'maxIndexHeaderBytes: $maxIndexHeaderBytes, '
      'maxBaseIndexBytes: $maxBaseIndexBytes)';
}

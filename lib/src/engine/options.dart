import 'package:meta/meta.dart';
import 'package:pro_binary/pro_binary.dart';

import '../backend/storage_backend.dart';
import '../codec/chunk_codec.dart';
import '../format/limits.dart';
import '../integrity/walpack_id.dart';

/// Controls when `WalPack` automatically triggers Copy-on-Write compaction.
@immutable
final class CompactionPolicy {
  /// Disables automatic compaction; callers invoke `compact()` manually.
  const CompactionPolicy.manual()
    : enabled = false,
      minWalBytes = 0,
      maxWalRatio = 0,
      maxWalFrames = 0;

  /// Enables automatic compaction whenever the WAL grows beyond thresholds.
  ///
  /// Triggers compaction after a `commit()` when either:
  /// - `stats.walFrameCount >= maxWalFrames`, or
  /// - `stats.walBytes >= minWalBytes` and
  ///   `stats.walBytes >= stats.snapshotBytes * maxWalRatio`.
  const CompactionPolicy.auto({
    this.minWalBytes = 2 * 1024 * 1024,
    this.maxWalRatio = 0.25,
    this.maxWalFrames = 512,
  }) : enabled = true;

  /// Whether automatic compaction is enabled.
  final bool enabled;

  /// Minimum WAL tail size in bytes before ratio-based compaction triggers.
  final int minWalBytes;

  /// Maximum ratio of WAL tail bytes to snapshot bytes once [minWalBytes] is
  /// reached.
  final double maxWalRatio;

  /// Maximum number of WAL frames allowed before triggering compaction.
  final int maxWalFrames;

  /// Returns `true` if [stats] exceeds this policy's thresholds.
  bool shouldCompact(WalPackStats stats) {
    if (!enabled) {
      return false;
    }
    if (stats.walFrameCount >= maxWalFrames) {
      return true;
    }
    if (stats.walBytes >= minWalBytes &&
        (stats.snapshotBytes == 0 ||
            stats.walBytes >= stats.snapshotBytes * maxWalRatio)) {
      return true;
    }
    return false;
  }
}

/// Sentinel distinguishing omitted arguments from explicit `null` in
/// [WalPackOptions.copyWith].
const _unset = Object();

/// Configuration options for opening and operating a `WalPack` container.
final class WalPackOptions {
  /// Creates [WalPackOptions].
  const WalPackOptions({
    this.appId,
    this.expectedAppId,
    this.createIfMissing = true,
    this.readOnly = false,
    this.autoRecoverTornTail = true,
    this.verifyChecksumOnRead = true,
    this.flushOnCommit = true,
    this.defaultCodecId = codecIdLz4,
    this.minCompressBytes = 256,
    this.codecs,
    this.lockStrategy,
    this.compactionPolicy = const CompactionPolicy.manual(),
    this.limits = const WalPackLimits.standard(),
    this.readCacheBytes = 0,
    this.writerPool,
    this.lockTimeout,
    this.webSafeIntegers = false,
    this.computeContentHash = true,
  });

  /// 4-character ASCII application identifier written when creating a new
  /// container (`null` leaves it unset).
  final String? appId;

  /// Expected 4-character ASCII application identifier verified when opening an
  /// existing container (`null` disables app ID checking).
  final String? expectedAppId;

  /// Whether opening a missing file creates a new empty container.
  final bool createIfMissing;

  /// Opens the container in read-only mode (mutations throw
  /// `WalPackReadOnlyException`).
  final bool readOnly;

  /// Automatically recovers and truncates incomplete WAL tail frames caused by
  /// an interrupted write or crash.
  final bool autoRecoverTornTail;

  /// Validates the CRC32-C checksum every time a chunk is read.
  final bool verifyChecksumOnRead;

  /// Flushes OS buffers to durable storage at the end of every commit.
  final bool flushOnCommit;

  /// Default codec ID used by `putChunk` when no per-chunk codec is specified.
  final int defaultCodecId;

  /// Minimum raw payload size in bytes required before compression is
  /// attempted (small chunks skip compression automatically).
  final int minCompressBytes;

  /// Registry of codecs available for encoding and decoding (`null` defaults to
  /// `CodecRegistry.standard()`).
  final CodecRegistry? codecs;

  /// Concurrency lock strategy (`null` defaults to `AdjacentLockStrategy` for
  /// `openFile` and `NoLockStrategy` for custom backends).
  final LockStrategy? lockStrategy;

  /// Automatic compaction policy evaluated after commits.
  final CompactionPolicy compactionPolicy;

  /// Safety bounds enforced against malformed or oversized container payloads.
  final WalPackLimits limits;

  /// Optional in-memory LRU cache capacity in bytes for decoded chunk payloads
  /// (`0` disables caching).
  ///
  /// When enabled, cached reads return an unmodifiable view without hitting
  /// disk or locks, and entries are automatically invalidated on writes,
  /// `sync()`, and `compact()`.
  final int readCacheBytes;

  /// Optional custom [BinaryWriterPool] for encoding metadata and typed chunks.
  final BinaryWriterPool? writerPool;

  /// Maximum time `WalPack.openFile`'s default lock strategy waits for a lock
  /// held by another process before throwing `WalPackLockException`
  /// (`null` waits indefinitely). Ignored when [lockStrategy] is provided.
  final Duration? lockTimeout;

  /// When `true`, rejects signed integer secondary index values outside the
  /// JavaScript 53-bit safe integer range (`-(2^53 - 1) .. 2^53 - 1`) on all
  /// platforms (including VM and WASM) so files remain strictly readable under
  /// `dart2js`.
  final bool webSafeIntegers;

  /// Whether to compute the 64-bit `ContentHash` on every `putChunk` (default
  /// `true`).
  ///
  /// Disable (`false`) to avoid hashing raw bytes when `ChunkMeta.contentHash`
  /// and `skipIfUnchanged` are not needed; chunks written while disabled store
  /// `ContentHash.zero` (any later `skipIfUnchanged: true` call safely treats
  /// `ContentHash.zero` as changed and computes a hash for the new version).
  final bool computeContentHash;

  /// Returns a copy of these options with the given fields replaced.
  WalPackOptions copyWith({
    Object? appId = _unset,
    Object? expectedAppId = _unset,
    bool? createIfMissing,
    bool? readOnly,
    bool? autoRecoverTornTail,
    bool? verifyChecksumOnRead,
    bool? flushOnCommit,
    int? defaultCodecId,
    int? minCompressBytes,
    Object? codecs = _unset,
    Object? lockStrategy = _unset,
    CompactionPolicy? compactionPolicy,
    WalPackLimits? limits,
    int? readCacheBytes,
    Object? writerPool = _unset,
    Object? lockTimeout = _unset,
    bool? webSafeIntegers,
    bool? computeContentHash,
  }) => WalPackOptions(
    appId: identical(appId, _unset) ? this.appId : appId as String?,
    expectedAppId: identical(expectedAppId, _unset)
        ? this.expectedAppId
        : expectedAppId as String?,
    createIfMissing: createIfMissing ?? this.createIfMissing,
    readOnly: readOnly ?? this.readOnly,
    autoRecoverTornTail: autoRecoverTornTail ?? this.autoRecoverTornTail,
    verifyChecksumOnRead: verifyChecksumOnRead ?? this.verifyChecksumOnRead,
    flushOnCommit: flushOnCommit ?? this.flushOnCommit,
    defaultCodecId: defaultCodecId ?? this.defaultCodecId,
    minCompressBytes: minCompressBytes ?? this.minCompressBytes,
    codecs: identical(codecs, _unset) ? this.codecs : codecs as CodecRegistry?,
    lockStrategy: identical(lockStrategy, _unset)
        ? this.lockStrategy
        : lockStrategy as LockStrategy?,
    compactionPolicy: compactionPolicy ?? this.compactionPolicy,
    limits: limits ?? this.limits,
    readCacheBytes: readCacheBytes ?? this.readCacheBytes,
    writerPool: identical(writerPool, _unset)
        ? this.writerPool
        : writerPool as BinaryWriterPool?,
    lockTimeout: identical(lockTimeout, _unset)
        ? this.lockTimeout
        : lockTimeout as Duration?,
    webSafeIntegers: webSafeIntegers ?? this.webSafeIntegers,
    computeContentHash: computeContentHash ?? this.computeContentHash,
  );
}

/// Live storage and sequence statistics for an open `WalPack` container.
@immutable
final class WalPackStats {
  /// Creates a [WalPackStats] snapshot.
  const WalPackStats({
    required this.generation,
    required this.baseSeq,
    required this.lastSeq,
    required this.totalBytes,
    required this.snapshotBytes,
    required this.walBytes,
    required this.chunkCount,
    required this.walChunkCount,
    required this.walFrameCount,
    required this.recoveredTornBytes,
    this.quarantinedTornBytes = 0,
    this.quarantinedTailPath,
    this.containerId = WalPackId.zero,
    this.snapshotId = WalPackId.zero,
  });

  /// Current compaction generation (`>= 1`).
  final int generation;

  /// Sequence number of the last compaction snapshot.
  final int baseSeq;

  /// Latest committed sequence number.
  final int lastSeq;

  /// Total size of the container in bytes.
  final int totalBytes;

  /// Size of the immutable snapshot + Base TOC prefix in bytes.
  final int snapshotBytes;

  /// Size of the Append-Only WAL tail in bytes.
  final int walBytes;

  /// Total number of live chunks accessible across snapshot + WAL.
  final int chunkCount;

  /// Number of live chunks whose latest version currently sits in the WAL tail.
  final int walChunkCount;

  /// Number of `CommitFrame` records currently in the WAL tail.
  final int walFrameCount;

  /// Total incomplete/torn WAL tail bytes discarded during open or sync.
  final int recoveredTornBytes;

  /// Total bytes from `COMT`-sealed but CRC-invalid trailing frames preserved
  /// into a quarantine sidecar file (`<path>.torn.<seq>`) before truncation.
  final int quarantinedTornBytes;

  /// Path or backend identifier of the most recent quarantined torn tail
  /// artifact (`<path>.torn.<seq>`), or `null` if none was created.
  final String? quarantinedTailPath;

  /// Stable 64-bit container identity preserved across `compact()`
  /// ([WalPackId.zero] on uncompacted pre-`0.4.0` containers or default stats).
  final WalPackId containerId;

  /// Per-snapshot 64-bit identity rotated on every `compact()`
  /// ([WalPackId.zero] on uncompacted pre-`0.4.0` containers or default stats).
  final WalPackId snapshotId;

  @override
  String toString() =>
      'WalPackStats(gen: $generation, baseSeq: $baseSeq, lastSeq: $lastSeq, '
      'containerId: ${containerId.toHex()}, '
      'snapshotId: ${snapshotId.toHex()}, '
      'totalBytes: $totalBytes, walBytes: $walBytes, '
      'chunks: $chunkCount, walFrames: $walFrameCount, '
      'recoveredTornBytes: $recoveredTornBytes, '
      'quarantinedTornBytes: $quarantinedTornBytes)';
}

/// Result of a full structural and checksum verification pass via
/// `verifyIntegrity()`.
@immutable
final class WalPackVerification {
  /// Creates a [WalPackVerification] report.
  const WalPackVerification({
    required this.isValid,
    required this.verifiedChunks,
    required this.verifiedWalFrames,
    required this.errors,
  });

  /// `true` if every header, TOC, chunk checksum, and WAL frame passed
  /// verification with zero trailing corruption.
  final bool isValid;

  /// Total number of live chunks whose checksums were verified.
  final int verifiedChunks;

  /// Total number of WAL frames whose checksums and offsets were verified.
  final int verifiedWalFrames;

  /// Diagnostic messages for every integrity issue discovered (empty if valid).
  final List<String> errors;

  @override
  String toString() =>
      'WalPackVerification(isValid: $isValid, '
      'verifiedChunks: $verifiedChunks, '
      'verifiedWalFrames: $verifiedWalFrames, '
      'errors: ${errors.length})';
}

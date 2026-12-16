import 'package:meta/meta.dart';

import '../errors.dart';
import '../format/wal_frame.dart';

/// Outcome returned by `WalPack.commit()`.
@immutable
sealed class CommitResult {
  /// Creates a [CommitResult].
  const CommitResult();

  /// Latest known transaction sequence number associated with this result
  /// (`actualSeq` for [CommitConflict]).
  int get seq;

  /// Returns this result as [CommitCommitted], throwing
  /// [WalPackConflictException] on [CommitConflict] or [StateError] on
  /// [CommitNoOp].
  CommitCommitted requireCommitted() => switch (this) {
    final CommitCommitted committed => committed,
    final CommitConflict conflict => throw WalPackConflictException(
      attempts: 1,
      expectedSeq: conflict.expectedSeq,
      actualSeq: conflict.actualSeq,
    ),
    final CommitNoOp noOp => throw StateError(
      'Expected a committed transaction, got $noOp',
    ),
  };

  /// Throws [WalPackConflictException] if this result is [CommitConflict],
  /// otherwise returns `this` ([CommitCommitted] or [CommitNoOp]).
  CommitResult throwIfConflict() => switch (this) {
    final CommitConflict conflict => throw WalPackConflictException(
      attempts: 1,
      expectedSeq: conflict.expectedSeq,
      actualSeq: conflict.actualSeq,
    ),
    _ => this,
  };
}

/// Returned when the transaction was atomically persisted into the WAL tail.
final class CommitCommitted extends CommitResult {
  /// Creates a [CommitCommitted] result.
  const CommitCommitted({
    required this.seq,
    required this.frameBytes,
    required this.frame,
    this.autoCompactionError,
  });

  /// Newly assigned monotonic transaction sequence number.
  @override
  final int seq;

  /// Number of bytes appended to the WAL tail for this transaction.
  final int frameBytes;

  /// Indexed frame metadata for the committed transaction.
  final WalFrame frame;

  /// Error raised by the automatic compaction that ran after this commit, or
  /// `null` if none ran or it succeeded.
  ///
  /// The commit itself is durable and applied regardless; do NOT retry it.
  final Object? autoCompactionError;

  @override
  String toString() =>
      'CommitCommitted(seq: $seq, frameBytes: $frameBytes, '
      'ops: ${frame.ops.length}, puts: ${frame.putChunks.length}, '
      'deletes: ${frame.deletedKeys.length})';
}

/// Returned when a commit builder queued no puts, deletes, or ops.
final class CommitNoOp extends CommitResult {
  /// Creates a [CommitNoOp] result.
  const CommitNoOp({required this.seq});

  /// Current sequence number (unchanged).
  @override
  final int seq;

  @override
  String toString() => 'CommitNoOp(seq: $seq)';
}

/// Returned when `expectedSeq` did not match the latest sequence on storage due
/// to a concurrent writer or compaction.
final class CommitConflict extends CommitResult {
  /// Creates a [CommitConflict] result.
  const CommitConflict({
    required this.expectedSeq,
    required this.actualSeq,
    required this.missingFrames,
    required this.wasCompacted,
    this.wasReplaced = false,
  });

  /// Sequence number the caller expected to commit on top of.
  final int expectedSeq;

  /// Actual latest sequence number currently on storage (now synced into the
  /// local handle).
  final int actualSeq;

  /// New WAL frames committed by external writers since [expectedSeq] (empty if
  /// [wasCompacted] is `true`).
  final List<WalFrame> missingFrames;

  /// `true` if an external process ran `compact()` while this handle lagged.
  final bool wasCompacted;

  /// `true` if the container at this path was externally replaced, recreated,
  /// rolled back, or diverged rather than monotonically compacted.
  final bool wasReplaced;

  @override
  int get seq => actualSeq;

  @override
  String toString() =>
      'CommitConflict(expectedSeq: $expectedSeq, actualSeq: $actualSeq, '
      'missingFrames: ${missingFrames.length}, wasCompacted: $wasCompacted, '
      'wasReplaced: $wasReplaced)';
}

/// Outcome returned by `WalPack.sync()`.
@immutable
sealed class SyncResult {
  /// Creates a [SyncResult].
  const SyncResult();
}

/// Returned when the container handle is already up to date with storage.
final class SyncUpToDate extends SyncResult {
  /// Creates a [SyncUpToDate] result.
  const SyncUpToDate({required this.seq});

  /// Current sequence number.
  final int seq;

  @override
  String toString() => 'SyncUpToDate(seq: $seq)';
}

/// Returned when external appends were incrementally applied from the WAL tail
/// without reloading the snapshot.
final class SyncAppended extends SyncResult {
  /// Creates a [SyncAppended] result.
  const SyncAppended({
    required this.fromSeq,
    required this.toSeq,
    required this.frames,
  });

  /// Previous local sequence number before synchronization.
  final int fromSeq;

  /// Updated sequence number after applying [frames].
  final int toSeq;

  /// New WAL frames appended since [fromSeq].
  final List<WalFrame> frames;

  @override
  String toString() =>
      'SyncAppended(fromSeq: $fromSeq, toSeq: $toSeq, '
      'frames: ${frames.length})';
}

/// Returned when an external process replaced the container via compaction or
/// external file replacement/rollback, causing this handle to reload the new
/// Base Snapshot cleanly.
final class SyncCompacted extends SyncResult {
  /// Creates a [SyncCompacted] result.
  const SyncCompacted({
    required this.generation,
    required this.seq,
    this.wasReplaced = false,
  });

  /// New compaction generation loaded from storage.
  final int generation;

  /// Latest sequence number after reloading.
  final int seq;

  /// `true` when the container was externally replaced, recreated, rolled back,
  /// or diverged rather than monotonically compacted from the same container
  /// lineage.
  final bool wasReplaced;

  @override
  String toString() =>
      'SyncCompacted(generation: $generation, seq: $seq, '
      'wasReplaced: $wasReplaced)';
}

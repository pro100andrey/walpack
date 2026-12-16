import '../format/secondary_index.dart';
import '../format/superblock.dart';
import '../format/toc.dart';
import '../format/wal_frame.dart';
import 'compactor.dart';
import 'index_store.dart';
import 'options.dart';
import 'wal_scanner.dart';

/// Immutable snapshot of container metadata decoded during `open` or full
/// reload after compaction.
typedef LoadedContainer = ({
  Superblock superblock,
  Map<String, ChunkMeta> chunks,
  SortedKeyIndex sortedKeys,
  SecondaryIndexStore indexes,
  List<WalFrame> walFrames,
  WalScanResult scan,
  int lastSeq,
});

/// Mutable in-memory state of an open `WalPack` container.
///
/// Centralizes state transitions across `open()`, `sync()`, `commit()`, and
/// `compact()` so every field stays mutually consistent.
final class ContainerState {
  /// Creates a [ContainerState] from an initial [LoadedContainer].
  ContainerState.fromLoaded(
    LoadedContainer loaded, {
    required this.recoveredTornBytes,
    required this.untruncatedTornBytes,
    this.untruncatedSealedTornSeq,
    this.quarantinedTornBytes = 0,
    this.quarantinedTailPath,
  }) : superblock = loaded.superblock,
       chunks = loaded.chunks,
       sortedKeys = loaded.sortedKeys,
       indexes = loaded.indexes,
       walFrames = loaded.walFrames,
       walEndOffset = loaded.scan.validEndOffset,
       lastSeq = loaded.lastSeq,
       walCorruption = loaded.scan.corruption {
    recountWalChunks();
  }

  /// Current active Superblock.
  Superblock superblock;

  /// Live chunk metadata keyed by chunk key.
  Map<String, ChunkMeta> chunks;

  /// Sorted primary-key index.
  SortedKeyIndex sortedKeys;

  /// Live secondary indexes.
  SecondaryIndexStore indexes;

  /// Indexed WAL frames in sequence order.
  List<WalFrame> walFrames;

  /// Byte offset immediately past the last valid WAL frame.
  int walEndOffset;

  /// Latest committed sequence number.
  int lastSeq;

  /// Monotonically incremented local state epoch, bumped on every frame apply,
  /// reload, or compaction so transient-handle reads detect replacements even
  /// when both `generation` and `lastSeq` match.
  var epoch = 0;

  /// Number of live chunks currently stored in the WAL tail.
  var walChunkCount = 0;

  /// Total torn tail bytes actually truncated and recovered by this handle.
  int recoveredTornBytes;

  /// Currently observed (not yet truncated) torn tail bytes at EOF.
  int untruncatedTornBytes;

  /// Sequence number of an untruncated `COMT`-sealed CRC-invalid tail frame
  /// pending quarantine before truncation, or `null`.
  int? untruncatedSealedTornSeq;

  /// Total bytes preserved into quarantine sidecar files before truncation.
  int quarantinedTornBytes;

  /// Path or identifier of the latest quarantined tail file, or `null`.
  String? quarantinedTailPath;

  /// Mid-WAL / sealed-frame corruption description (read-only salvage mode).
  String? walCorruption;

  /// Replaces all state from a freshly reloaded [LoadedContainer] (e.g. after
  /// an external or post-swap compaction reload).
  void replaceFromLoaded(
    LoadedContainer reloaded, {
    bool accumulateRecoveredTorn = false,
  }) {
    superblock = reloaded.superblock;
    chunks = reloaded.chunks;
    sortedKeys = reloaded.sortedKeys;
    indexes = reloaded.indexes;
    walFrames = reloaded.walFrames;
    walEndOffset = reloaded.scan.validEndOffset;
    lastSeq = reloaded.lastSeq;
    if (accumulateRecoveredTorn) {
      recoveredTornBytes += reloaded.scan.tornBytes;
      untruncatedTornBytes = 0;
      untruncatedSealedTornSeq = null;
    } else {
      untruncatedTornBytes = reloaded.scan.tornBytes;
      untruncatedSealedTornSeq = reloaded.scan.sealedTornSeq;
    }
    walCorruption = reloaded.scan.corruption;
    recountWalChunks();
    epoch++;
  }

  /// Replaces all state from a completed local [CompactionOutput].
  void replaceFromCompaction(CompactionOutput output) {
    superblock = output.superblock;
    chunks = output.chunks;
    sortedKeys = SortedKeyIndex.fromSnapshotKeys(output.sortedKeys);
    indexes = output.indexes;
    walFrames = output.walFrames;
    walEndOffset = output.walEndOffset;
    lastSeq = walFrames.isEmpty ? superblock.baseSeq : walFrames.last.seq;
    if (untruncatedTornBytes > 0) {
      recoveredTornBytes += untruncatedTornBytes;
      untruncatedTornBytes = 0;
    }
    untruncatedSealedTornSeq = null;
    walCorruption = null;
    recountWalChunks();
    epoch++;
  }

  /// Applies a verified [WalFrame] into the live in-memory indexes.
  void applyFrame(
    WalFrame frame, {
    void Function(String key)? onKeyInvalidated,
  }) {
    walFrames.add(frame);
    for (final key in frame.deletedKeys) {
      final removed = chunks.remove(key);
      if (removed != null && removed.isInWal) {
        walChunkCount--;
      }
      sortedKeys.remove(key);
      indexes.applyChunkDelete(key);
      onKeyInvalidated?.call(key);
    }
    for (final put in frame.putChunks) {
      final prev = chunks[put.key];
      if (prev == null || !prev.isInWal) {
        walChunkCount++;
      }
      chunks[put.key] = put;
      sortedKeys.add(put.key);
      indexes.applyChunkPut(
        put.key,
        frame.putIndexes[put.key] ?? ChunkIndexData.empty,
      );
      onKeyInvalidated?.call(put.key);
    }
    lastSeq = frame.seq;
    epoch++;
  }

  /// Recomputes [walChunkCount] from [chunks].
  void recountWalChunks() {
    var count = 0;
    for (final meta in chunks.values) {
      if (meta.isInWal) {
        count++;
      }
    }
    walChunkCount = count;
  }

  /// Builds an immutable [WalPackStats] snapshot from current state.
  WalPackStats buildStats() => WalPackStats(
    generation: superblock.generation,
    baseSeq: superblock.baseSeq,
    lastSeq: lastSeq,
    totalBytes: walEndOffset,
    snapshotBytes: superblock.walStartOffset,
    walBytes: walEndOffset - superblock.walStartOffset,
    chunkCount: chunks.length,
    walChunkCount: walChunkCount,
    walFrameCount: walFrames.length,
    recoveredTornBytes: recoveredTornBytes + untruncatedTornBytes,
    quarantinedTornBytes: quarantinedTornBytes,
    quarantinedTailPath: quarantinedTailPath,
    containerId: superblock.containerId,
    snapshotId: superblock.snapshotId,
  );
}

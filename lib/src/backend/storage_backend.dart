import 'dart:typed_data';

import '../integrity/walpack_id.dart';

/// Random-access I/O abstraction underlying `WalPack`.
///
/// Implement this interface to host `WalPack` containers on alternative storage
/// engines such as in-memory buffers, encrypted wrappers, fault injectors, or
/// browser Web OPFS / IndexedDB backends.
abstract interface class StorageBackend {
  /// Returns the current byte length of the container (`0` if empty/new).
  Future<int> length();

  /// Reads up to [length] bytes starting at byte [offset].
  ///
  /// Throws [RangeError] if `offset < 0` or `offset + length` exceeds length.
  Future<Uint8List> readAt(int offset, int length);

  /// Writes all [segments] sequentially starting at [offset].
  ///
  /// Implementations may use scatter-gather / buffered writes to avoid
  /// copying large segment payloads.
  Future<void> writeSegmentsAt(int offset, List<Uint8List> segments);

  /// Resizes the container to [newLength] bytes (shrinking discards tail
  /// bytes).
  Future<void> truncate(int newLength);

  /// Flushes buffered OS writes to durable storage.
  Future<void> flush();

  /// Atomically swaps the container's contents with a fresh backend built by
  /// [buildTemp].
  ///
  /// Implementations should build the temp target cleanly, invoke `flush()`,
  /// atomically replace the live backing store (e.g. `rename`), and rebind
  /// subsequent operations to the new store.
  Future<void> atomicReplace(
    Future<void> Function(StorageBackend temp) buildTemp,
  );

  /// Re-opens the underlying storage descriptor after an external compaction
  /// replaced the file on disk.
  Future<void> reopen();

  /// Releases all resources held by this backend.
  Future<void> close();
}

/// Optional high-throughput copy capability implemented by backends (such as
/// `IoStorageBackend` and `MemoryStorageBackend`) that can copy raw ranges into
/// another [StorageBackend] using a single reusable buffer.
abstract interface class FastCopyStorageBackend implements StorageBackend {
  /// Streams [length] bytes starting at [sourceOffset] to [dest] at
  /// [destOffset].
  Future<void> copyRangeTo({
    required int sourceOffset,
    required int length,
    required StorageBackend dest,
    required int destOffset,
  });
}

/// Optional capability for backends that re-resolve their storage location on
/// every operation instead of pinning one open descriptor (for example the
/// Windows file backend, which closes its handle between calls).
///
/// Such backends observe an external `compact()` replacement immediately, so
/// `WalPack` re-validates the compaction generation before every read to
/// avoid resolving stale offsets against the new file.
abstract interface class TransientHandleStorageBackend
    implements StorageBackend {
  /// Whether each operation re-opens the underlying storage location.
  bool get reopensOnEachAccess;
}

/// Optional capability for backends that expose hooks immediately before and
/// immediately after the atomic replacement (`rename()` / buffer swap) commits.
///
/// Used by `WalPack` to implement two-phase lock-file generation updates and
/// detect post-swap failures cleanly without breaking existing [StorageBackend]
/// implementations.
abstract interface class AtomicSwapLifecycleBackend implements StorageBackend {
  /// Like [atomicReplace], invoking [onBeforeSwap] right before the atomic
  /// swap executes and [onAfterSwap] immediately after the swap succeeds.
  Future<void> atomicReplaceWithHooks(
    Future<void> Function(StorageBackend temp) buildTemp, {
    void Function()? onBeforeSwap,
    void Function()? onAfterSwap,
  });
}

/// Optional capability for backends that can preserve a truncated,
/// `COMT`-sealed tail frame into a sidecar quarantine artifact
/// (`<path>.torn.<seq>`) before healing the container so data is never
/// silently lost when distinguishing out-of-order power-loss writeback from
/// bit-rot is impossible.
abstract interface class QuarantineStorageBackend implements StorageBackend {
  /// Copies `[offset, offset + length)` into a durable quarantine artifact for
  /// [seq] before the caller truncates the tail, returning the artifact path
  /// or identifier (or `null` if nothing was saved).
  Future<String?> quarantineTornTail({
    required int offset,
    required int length,
    required int seq,
  });
}

/// Result of inspecting the backing path/location of a
/// [PathIdentityStorageBackend] against the handle's currently bound storage.
enum PathIdentityStatus {
  /// The open handle points to the same underlying file and its metadata has
  /// not changed outside writes performed by this handle.
  unchanged,

  /// The path now resolves to a different inode/backing object (e.g. `mv`,
  /// `rm` + recreate, `git checkout`, `compact()`, or symlink retarget).
  inodeChanged,

  /// The same inode/backing object was modified outside this handle (e.g. a
  /// peer WAL append or in-place `cp` / `git restore`).
  sameInodeModified,

  /// No file currently exists at the path (`ENOENT`, e.g. during a delete +
  /// recreate window).
  missing,
}

/// Optional [StorageBackend] capability for checking whether the underlying
/// storage path still points to the same unmodified backing object.
abstract interface class PathIdentityStorageBackend implements StorageBackend {
  /// Compares the live storage path against this handle's last known metadata.
  Future<PathIdentityStatus> checkPathIdentity();

  /// Advances this handle's known metadata baseline to the snapshot most
  /// recently observed by [checkPathIdentity] on the same backing object after
  /// external in-place modifications ([PathIdentityStatus.sameInodeModified])
  /// have been reconciled without calling [reopen].
  Future<void> acknowledgePathIdentity();
}

/// Optional [StorageBackend] capability for emitting native filesystem change
/// notifications to drive low-latency hybrid `WalPack.watch()`.
abstract interface class WatchableStorageBackend implements StorageBackend {
  /// Returns a stream that emits an event whenever the container path (or its
  /// symlink target) changes on disk, or `null` if OS events are unavailable.
  Stream<void>? watchPathEvents();
}

/// Inter-process / inter-handle concurrency locking abstraction.
///
/// Note that [withSharedLock] and [withExclusiveLock] may be called
/// sequentially inside an already serialized intra-isolate critical section, so
/// custom implementations must guard cross-process access safely.
abstract interface class LockStrategy {
  /// Acquires a shared (reader) lock, runs [action], and releases the lock.
  Future<T> withSharedLock<T>(Future<T> Function() action);

  /// Acquires an exclusive (writer/compactor) lock, runs [action], and releases
  /// the lock.
  Future<T> withExclusiveLock<T>(Future<T> Function() action);

  /// Releases any lock descriptors or handles maintained by this strategy.
  Future<void> close();
}

/// Full 32-byte two-phase compaction generation and snapshot identity state
/// persisted inside a lock file.
typedef LockSnapshotState = ({
  int committed,
  int pending,
  WalPackId containerId,
  WalPackId snapshotId,
});

/// Optional [LockStrategy] capability that persists the container's two-phase
/// compaction generation and 64-bit `containerId`/`snapshotId` inside the lock
/// descriptor so peers detect external compactions, mid-swap crashes, and
/// container recreations without reopening data descriptors unnecessarily.
abstract interface class SnapshotIdentityLockStrategy implements LockStrategy {
  /// Reads the committed/pending generations and snapshot identity while
  /// holding [withSharedLock] or [withExclusiveLock].
  LockSnapshotState readSnapshotStateSync();

  /// Stores the committed/pending generations and snapshot identity while
  /// holding [withExclusiveLock].
  void writeSnapshotStateSync({
    required int committed,
    required int pending,
    required WalPackId containerId,
    required WalPackId snapshotId,
  });
}

/// No-op [LockStrategy] for single-process, in-memory, or read-only containers.
final class NoLockStrategy implements LockStrategy {
  /// Creates a [NoLockStrategy].
  const NoLockStrategy();

  @override
  Future<T> withSharedLock<T>(Future<T> Function() action) => action();

  @override
  Future<T> withExclusiveLock<T>(Future<T> Function() action) => action();

  @override
  Future<void> close() async {}
}

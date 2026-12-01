import 'dart:typed_data';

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

/// Optional [LockStrategy] capability that persists the container compaction
/// generation inside the lock descriptor itself so peers avoid reopening the
/// data file on every commit or `sync()` check.
abstract interface class GenerationAwareLockStrategy implements LockStrategy {
  /// Reads the stored compaction generation (`0` if uninitialized), callable
  /// while holding [withSharedLock] or [withExclusiveLock].
  int readGenerationSync();

  /// Stores [generation] inside the lock descriptor, callable while holding
  /// [withExclusiveLock].
  void writeGenerationSync(int generation);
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

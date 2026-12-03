import 'dart:typed_data';

import '../backend/async_mutex.dart';
import '../backend/memory_backend.dart';
import '../backend/storage_backend.dart';
import '../errors.dart';

/// One in-memory "file" that several `WalPack` handles can open at once, to
/// test multi-process behaviour (live `sync()`, `watch()`, OCC conflicts,
/// peer compaction) without touching the disk. Works on every platform.
///
/// ```dart
/// final storage = SharedMemoryStorage();
/// final a = await WalPack.open(
///   backend: storage.openBackend(),
///   options: WalPackOptions(lockStrategy: storage.openLock()),
/// );
/// final b = await WalPack.open(
///   backend: storage.openBackend(),
///   options: WalPackOptions(lockStrategy: storage.openLock()),
/// );
/// ```
final class SharedMemoryStorage {
  /// Creates shared storage, optionally seeded with container [initialBytes].
  SharedMemoryStorage({Uint8List? initialBytes})
    : _memory = initialBytes == null
          ? MemoryStorageBackend()
          : MemoryStorageBackend.fromBytes(initialBytes);

  final MemoryStorageBackend _memory;
  final _mutex = AsyncMutex();
  var _committedGeneration = 0;
  var _pendingGeneration = 0;

  /// Current container bytes.
  Uint8List toBytes() => _memory.toBytes();

  /// Quarantined tail frames saved before healing, keyed by `seq`.
  Map<int, Uint8List> get quarantinedTails => _memory.quarantinedTails;

  /// Opens a new backend view; each `WalPack` handle needs its own.
  StorageBackend openBackend() => _SharedMemoryBackend(_memory);

  /// Opens a new lock strategy; each `WalPack` handle needs its own.
  ///
  /// All locks of one storage are mutually exclusive (shared locks are
  /// serialized too, which is valid and keeps tests deterministic) and share
  /// the compaction generation like the native file locks do.
  // ignore: use_to_and_as_if_applicable, opens a new handle, not a conversion.
  LockStrategy openLock() => _SharedMemoryLock(this);
}

/// Every view reads the shared buffer directly, so like a Windows file
/// handle it observes a peer's compaction immediately; reporting
/// [reopensOnEachAccess] makes `WalPack` re-validate before reads.
final class _SharedMemoryBackend
    implements
        FastCopyStorageBackend,
        TransientHandleStorageBackend,
        AtomicSwapLifecycleBackend,
        QuarantineStorageBackend {
  _SharedMemoryBackend(this._inner);

  final MemoryStorageBackend _inner;
  var _closed = false;

  @override
  bool get reopensOnEachAccess => true;

  void _ensureOpen() {
    if (_closed) {
      throw StateError('Shared memory backend view has been closed');
    }
  }

  @override
  Future<int> length() {
    _ensureOpen();
    return _inner.length();
  }

  @override
  Future<Uint8List> readAt(int offset, int length) {
    _ensureOpen();
    return _inner.readAt(offset, length);
  }

  @override
  Future<void> writeSegmentsAt(int offset, List<Uint8List> segments) {
    _ensureOpen();
    return _inner.writeSegmentsAt(offset, segments);
  }

  @override
  Future<void> truncate(int newLength) {
    _ensureOpen();
    return _inner.truncate(newLength);
  }

  @override
  Future<void> flush() {
    _ensureOpen();
    return _inner.flush();
  }

  @override
  Future<void> atomicReplace(
    Future<void> Function(StorageBackend temp) buildTemp,
  ) {
    _ensureOpen();
    return _inner.atomicReplace(buildTemp);
  }

  @override
  Future<void> atomicReplaceWithHooks(
    Future<void> Function(StorageBackend temp) buildTemp, {
    void Function()? onBeforeSwap,
    void Function()? onAfterSwap,
  }) {
    _ensureOpen();
    return _inner.atomicReplaceWithHooks(
      buildTemp,
      onBeforeSwap: onBeforeSwap,
      onAfterSwap: onAfterSwap,
    );
  }

  @override
  Future<void> copyRangeTo({
    required int sourceOffset,
    required int length,
    required StorageBackend dest,
    required int destOffset,
  }) {
    _ensureOpen();
    return _inner.copyRangeTo(
      sourceOffset: sourceOffset,
      length: length,
      dest: dest,
      destOffset: destOffset,
    );
  }

  @override
  Future<String?> quarantineTornTail({
    required int offset,
    required int length,
    required int seq,
  }) {
    _ensureOpen();
    return _inner.quarantineTornTail(offset: offset, length: length, seq: seq);
  }

  @override
  Future<void> reopen() async => _ensureOpen();

  @override
  Future<void> close() async => _closed = true;
}

final class _SharedMemoryLock implements TwoPhaseGenerationLockStrategy {
  _SharedMemoryLock(this._storage);

  final SharedMemoryStorage _storage;
  var _held = false;
  var _exclusive = false;
  var _closed = false;

  Future<T> _run<T>(Future<T> Function() action, {required bool exclusive}) {
    if (_closed) {
      return Future<T>.error(
        const WalPackLockException('LockStrategy has been closed'),
      );
    }
    return _storage._mutex.synchronized(() async {
      _held = true;
      _exclusive = exclusive;
      try {
        return await action();
      } finally {
        _held = false;
        _exclusive = false;
      }
    });
  }

  @override
  Future<T> withSharedLock<T>(Future<T> Function() action) =>
      _run(action, exclusive: false);

  @override
  Future<T> withExclusiveLock<T>(Future<T> Function() action) =>
      _run(action, exclusive: true);

  @override
  int readGenerationSync() {
    if (!_held) {
      throw const WalPackLockException(
        'readGenerationSync must be called while holding lock',
      );
    }
    return _storage._committedGeneration;
  }

  @override
  ({int committed, int pending}) readGenerationStateSync() {
    if (!_held) {
      throw const WalPackLockException(
        'readGenerationStateSync must be called while holding lock',
      );
    }
    return (
      committed: _storage._committedGeneration,
      pending: _storage._pendingGeneration,
    );
  }

  @override
  void writeGenerationSync(int generation) =>
      writeGenerationStateSync(committed: generation, pending: generation);

  @override
  void writeGenerationStateSync({
    required int committed,
    required int pending,
  }) {
    if (!_exclusive) {
      throw const WalPackLockException(
        'writeGenerationStateSync must be called while holding an exclusive '
        'lock',
      );
    }
    _storage
      .._committedGeneration = committed
      .._pendingGeneration = pending;
  }

  @override
  Future<void> close() async => _closed = true;
}

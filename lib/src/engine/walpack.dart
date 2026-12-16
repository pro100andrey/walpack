import 'dart:async';
import 'dart:typed_data';

import 'package:pro_binary/pro_binary.dart';

import '../backend/async_rw_lock.dart';
import '../backend/memory_backend.dart';
import '../backend/storage_backend.dart';
import '../codec/chunk_codec.dart';
import '../errors.dart';
import '../format/constants.dart';
import '../format/superblock.dart';
import '../format/toc.dart';
import '../format/wal_frame.dart';
import '../integrity/crc32c.dart';
import '../integrity/walpack_id.dart';
import '../io/io_stub.dart' if (dart.library.io) '../io/io_native.dart';
import 'chunk_reader.dart';
import 'commit_builder.dart';
import 'compactor.dart';
import 'container_loader.dart';
import 'container_state.dart';
import 'index_store.dart';
import 'options.dart';
import 'results.dart';
import 'verifier.dart';
import 'wal_scanner.dart';

const int _copyBufferBytes = 1024 * 1024;

/// High-performance, crash-safe, single-file binary container combining an
/// immutable chunked snapshot with an append-only CRC32-C Write-Ahead Log
/// (WAL).
///
/// Use [WalPack.openFile] on native platforms, [WalPack.inMemory] for zero-disk
/// containers (including Web/WASM), or [WalPack.open] with any custom
/// [StorageBackend].
final class WalPack {
  WalPack._({
    required StorageBackend backend,
    required LockStrategy lockStrategy,
    required WalPackOptions options,
    required CodecRegistry codecs,
    required BinaryWriterPool writerPool,
    required ContainerState state,
    String? path,
    LockSnapshotState? observedLockState,
    int? knownTornTailOffset,
    int? knownTornTailFileLength,
  }) : _backend = backend,
       _lockStrategy = lockStrategy,
       _options = options,
       _codecs = codecs,
       _writerPool = writerPool,
       _path = path,
       _readCache = options.readCacheBytes > 0
           ? ChunkReadCache(options.readCacheBytes)
           : null,
       _state = state,
       _observedLockState = observedLockState,
       _knownTornTailOffset = knownTornTailOffset,
       _knownTornTailFileLength = knownTornTailFileLength,
       _readsMustRevalidate =
           lockStrategy is! NoLockStrategy &&
           backend is TransientHandleStorageBackend &&
           backend.reopensOnEachAccess;

  /// Opens (or creates) a file-backed container at [path].
  ///
  /// Defaults to `AdjacentLockStrategy(path)` (a `<path>.lock` file next to
  /// the container) for safe multi-process coordination unless overridden in
  /// `options.lockStrategy`. The backend and lock strategy are closed if
  /// opening fails.
  ///
  /// Keep every handle to a container file in **one isolate per process**:
  /// POSIX record locks belong to the process, so a second isolate (e.g. a
  /// Flutter `compute()` worker) closing its own descriptor silently drops
  /// the locks held by the first. Separate processes are fine.
  static Future<WalPack> openFile(
    String path, {
    WalPackOptions options = const WalPackOptions(),
  }) async {
    final backend = await openNativeFileBackend(
      path,
      createIfMissing: options.createIfMissing,
      readOnly: options.readOnly,
    );
    final lockStrategy =
        options.lockStrategy ??
        defaultNativeLockStrategy(
          path,
          readOnly: options.readOnly,
          timeout: options.lockTimeout,
        );

    try {
      return await _open(
        backend: backend,
        options: options.copyWith(lockStrategy: lockStrategy),
        path: path,
      );
    } on Object catch (error) {
      await lockStrategy.close();
      await backend.close();
      if (error is WalPackCorruptException) {
        throw error.withPath(path);
      }
      rethrow;
    }
  }

  /// Opens a pure-Dart in-memory container (optionally seeded from existing
  /// serialized [initialBytes]), portable across Native VM, WASM, and Web.
  static Future<WalPack> inMemory({
    WalPackOptions options = const WalPackOptions(),
    Uint8List? initialBytes,
  }) async {
    final backend = initialBytes == null
        ? MemoryStorageBackend()
        : MemoryStorageBackend.fromBytes(initialBytes);
    try {
      return await open(backend: backend, options: options);
    } on Object {
      await backend.close();
      rethrow;
    }
  }

  /// Opens a [WalPack] backed by an arbitrary [StorageBackend].
  ///
  /// On success the returned handle owns [backend] and
  /// `options.lockStrategy` and closes both in [close]. If opening throws,
  /// ownership stays with the caller, who must close them.
  static Future<WalPack> open({
    required StorageBackend backend,
    WalPackOptions options = const WalPackOptions(),
  }) => _open(backend: backend, options: options);

  static Future<WalPack> _open({
    required StorageBackend backend,
    required WalPackOptions options,
    String? path,
  }) async {
    final codecs = options.codecs ?? CodecRegistry.standard();
    _validateOptions(options, codecs);
    final lockStrategy = options.lockStrategy ?? const NoLockStrategy();
    final hasCrossProcessLocks = lockStrategy is! NoLockStrategy;
    final writerPool = options.writerPool ?? BinaryWriterPool.global;
    final resolvedOptions = options.copyWith(
      codecs: codecs,
      lockStrategy: lockStrategy,
      writerPool: writerPool,
    );

    if (options.appId != null) {
      encodeAppId(options.appId);
    }
    if (options.expectedAppId != null) {
      encodeAppId(options.expectedAppId);
    }

    var lockGenNeedsSync = false;
    LockSnapshotState? observedLockState;
    final LoadedContainer initialLoaded;

    if (hasCrossProcessLocks) {
      final sharedLoaded = await lockStrategy.withSharedLock(() async {
        try {
          await backend.reopen();
        } on WalPackNotFoundException {
          if (options.readOnly || !options.createIfMissing) {
            rethrow;
          }
          return null;
        }
        final len = await backend.length();
        if (len == 0) {
          return null;
        }
        final res = await loadFullFromBackend(
          backend: backend,
          expectedAppId: options.expectedAppId,
          autoRecoverTornTail: options.autoRecoverTornTail,
          readOnly: options.readOnly,
          limits: options.limits,
        );
        if (!options.readOnly &&
            lockStateNeedsSync(lockStrategy, res.superblock)) {
          lockGenNeedsSync = true;
        }
        final lockState = _readLockSnapshotStateFor(lockStrategy);
        if (lockState != null && lockState.pending == lockState.committed) {
          observedLockState = lockState;
        }
        return res;
      });

      if (sharedLoaded != null) {
        initialLoaded = sharedLoaded;
      } else {
        if (options.readOnly || !options.createIfMissing) {
          throw WalPackCorruptException(
            options.readOnly
                ? 'Cannot initialize empty container in read-only mode'
                : 'Container is empty and createIfMissing is false',
          );
        }
        initialLoaded = await lockStrategy.withExclusiveLock(() async {
          var exists = true;
          try {
            await backend.reopen();
          } on WalPackNotFoundException {
            exists = false;
          }
          if (!exists || await backend.length() == 0) {
            await initializeEmptyContainer(
              backend: backend,
              appId: options.appId,
              writerPool: writerPool,
              lockStrategy: lockStrategy,
            );
            await backend.reopen();
          }
          final res = await loadFullFromBackend(
            backend: backend,
            expectedAppId: options.expectedAppId,
            autoRecoverTornTail: options.autoRecoverTornTail,
            readOnly: options.readOnly,
            limits: options.limits,
          );
          if (lockStateNeedsSync(lockStrategy, res.superblock)) {
            writeLockStateForSuperblock(lockStrategy, res.superblock);
          }
          lockGenNeedsSync = false;
          observedLockState = _readLockSnapshotStateFor(lockStrategy);
          return res;
        });
      }
    } else {
      final fileLength = await backend.length();
      if (fileLength == 0) {
        if (options.readOnly || !options.createIfMissing) {
          throw WalPackCorruptException(
            options.readOnly
                ? 'Cannot initialize empty container in read-only mode'
                : 'Container is empty and createIfMissing is false',
          );
        }
        await lockStrategy.withExclusiveLock(() async {
          if (await backend.length() == 0) {
            await initializeEmptyContainer(
              backend: backend,
              appId: options.appId,
              writerPool: writerPool,
              lockStrategy: lockStrategy,
            );
          }
        });
      }
      initialLoaded = await lockStrategy.withSharedLock(
        () => loadFullFromBackend(
          backend: backend,
          expectedAppId: options.expectedAppId,
          autoRecoverTornTail: options.autoRecoverTornTail,
          readOnly: options.readOnly,
          limits: options.limits,
        ),
      );
    }

    var loaded = initialLoaded;
    var recoveredTorn = 0;
    var untruncatedTorn = 0;
    int? untruncatedSealedSeq;
    var quarantinedBytes = 0;
    String? quarantinedPath;

    if (!options.readOnly && (loaded.scan.hadTornTail || lockGenNeedsSync)) {
      final healed = await healTornTailAndSyncLockGeneration(
        backend: backend,
        lockStrategy: lockStrategy,
        hasCrossProcessLocks: hasCrossProcessLocks,
        current: loaded,
        expectedAppId: options.expectedAppId,
        autoRecoverTornTail: options.autoRecoverTornTail,
        limits: options.limits,
      );
      loaded = healed.loaded;
      recoveredTorn = healed.recoveredTornBytes;
      quarantinedBytes = healed.quarantinedTornBytes;
      quarantinedPath = healed.quarantinedTailPath;
      if (hasCrossProcessLocks) {
        observedLockState = (
          committed: loaded.superblock.generation,
          pending: loaded.superblock.generation,
          containerId: loaded.superblock.containerId,
          snapshotId: loaded.superblock.snapshotId,
        );
      }
    } else if (loaded.scan.hadTornTail) {
      untruncatedTorn = loaded.scan.tornBytes;
      untruncatedSealedSeq = loaded.scan.sealedTornSeq;
    }

    // Cache an unreadable tail so `watch()` does not rescan it every tick.
    int? knownTailOffset;
    int? knownTailFileLength;
    if (untruncatedTorn > 0) {
      knownTailOffset = loaded.scan.validEndOffset;
      knownTailFileLength = loaded.scan.validEndOffset + untruncatedTorn;
    } else if (loaded.scan.corruption != null) {
      knownTailOffset = loaded.scan.validEndOffset;
      knownTailFileLength = await backend.length();
    }

    final state = ContainerState.fromLoaded(
      loaded,
      recoveredTornBytes: recoveredTorn,
      untruncatedTornBytes: untruncatedTorn,
      untruncatedSealedTornSeq: untruncatedSealedSeq,
      quarantinedTornBytes: quarantinedBytes,
      quarantinedTailPath: quarantinedPath,
    );

    return WalPack._(
      backend: backend,
      lockStrategy: lockStrategy,
      options: resolvedOptions,
      codecs: codecs,
      writerPool: writerPool,
      state: state,
      path: path,
      observedLockState: observedLockState,
      knownTornTailOffset: knownTailOffset,
      knownTornTailFileLength: knownTailFileLength,
    );
  }

  final StorageBackend _backend;
  final LockStrategy _lockStrategy;
  final WalPackOptions _options;
  final CodecRegistry _codecs;
  final BinaryWriterPool _writerPool;
  final String? _path;
  final ChunkReadCache? _readCache;
  final _rwLock = AsyncRwLock();
  final bool _readsMustRevalidate;
  final ContainerState _state;

  /// Active `watch()` streams mapped to their stop/cancel callbacks.
  final _watchers = <StreamController<SyncResult>, void Function()>{};

  /// Lock-file snapshot state observed by the last sync/read revalidation
  /// (never cached while a two-phase compaction swap is pending).
  LockSnapshotState? _observedLockState;

  /// Set before reopening or when the backing path went missing (`ENOENT`) so
  /// the next sync is guaranteed to reopen and inspect the full `Superblock`
  /// even if an intermediate check failed on a half-written file.
  var _pendingFullReload = false;

  /// Cached geometry of an unreadable tail (an untruncated torn tail, or the
  /// mid-WAL corruption a read-only handle stopped at) so `watch()` skips
  /// rescanning it while the file is unchanged.
  int? _knownTornTailOffset;
  int? _knownTornTailFileLength;

  /// Set when a rollback `truncate()` failed after a partial write so the next
  /// commit knows to truncate excess tail bytes.
  var _needsTailTruncate = false;

  /// Non-null if post-compaction reload failed and this handle must not be
  /// used again.
  Object? _poisonedError;

  var _hasUnflushedWrites = false;
  var _closed = false;

  /// Underlying [StorageBackend] backing this container.
  StorageBackend get backend => _backend;

  /// Current compaction generation (`>= 1`).
  int get generation => _state.superblock.generation;

  /// Highest sequence number baked into the current Base Snapshot.
  int get baseSeq => _state.superblock.baseSeq;

  /// Latest committed transaction sequence number.
  int get lastSeq => _state.lastSeq;

  /// Optional 4-character ASCII application identifier (`null` if unset).
  String? get appId => _state.superblock.appId;

  /// Stable 64-bit container identity preserved across [compact]
  /// ([WalPackId.zero] only on uncompacted pre-`0.4.0` containers).
  WalPackId get containerId => _state.superblock.containerId;

  /// Per-snapshot 64-bit identity rotated on every [compact]
  /// ([WalPackId.zero] only on uncompacted pre-`0.4.0` containers).
  WalPackId get snapshotId => _state.superblock.snapshotId;

  /// Number of live chunks accessible across Base Snapshot and WAL tail.
  int get chunkCount {
    _ensureOpen();
    return _state.chunks.length;
  }

  /// Live (not copied) iterable of all chunk keys in unspecified order.
  ///
  /// Do not iterate it across an `await` that may commit or [sync]; copy it
  /// first (`chunkKeys.toList()`) or use [keysInRange] for sorted snapshots.
  Iterable<String> get chunkKeys {
    _ensureOpen();
    return _state.chunks.keys;
  }

  /// Iterable of all registered integer secondary index names.
  Iterable<String> get intIndexNames {
    _ensureOpen();
    return _state.indexes.intIndexNames;
  }

  /// Iterable of all registered string secondary index names.
  Iterable<String> get stringIndexNames {
    _ensureOpen();
    return _state.indexes.stringIndexNames;
  }

  /// Snapshot list of all live [ChunkMeta] entries.
  List<ChunkMeta> get chunks {
    _ensureOpen();
    return List<ChunkMeta>.unmodifiable(_state.chunks.values);
  }

  /// Returns live chunk keys matching [prefix] in sorted lexicographic order
  /// via O(log N + K) binary search.
  ///
  /// Pass the last key of the previous page as [startAfter] to paginate.
  List<String> keysWithPrefix(String prefix, {int? limit, String? startAfter}) {
    _ensureOpen();
    return _prefixKeys(prefix, limit: limit, startAfter: startAfter);
  }

  List<String> _prefixKeys(String prefix, {int? limit, String? startAfter}) {
    if (startAfter == null) {
      return _state.sortedKeys.keysWithPrefix(prefix, limit: limit);
    }
    final pastPrefix = startAfter.compareTo(prefix) >= 0;
    return _state.sortedKeys.keysInRange(
      start: pastPrefix ? startAfter : prefix,
      end: prefix.isEmpty ? null : prefixUpperBound(prefix),
      includeStart: !pastPrefix,
      limit: limit,
    );
  }

  /// Returns live chunk keys in `[start, end)` (configurable inclusiveness) in
  /// sorted lexicographic order via O(log N + K) binary search.
  List<String> keysInRange({
    String? start,
    String? end,
    bool includeStart = true,
    bool includeEnd = false,
    int? limit,
  }) {
    _ensureOpen();
    return _state.sortedKeys.keysInRange(
      start: start,
      end: end,
      includeStart: includeStart,
      includeEnd: includeEnd,
      limit: limit,
    );
  }

  /// Returns chunk keys whose secondary integer index [indexName] falls within
  /// `[min, max]` in ascending `(value, key)` order via O(log N + K) binary
  /// search.
  List<String> queryIntIndex(
    String indexName, {
    int? min,
    int? max,
    bool includeMin = true,
    bool includeMax = true,
    int? limit,
  }) {
    _ensureOpen();
    return _state.indexes.queryInt(
      indexName,
      min: min,
      max: max,
      includeMin: includeMin,
      includeMax: includeMax,
      limit: limit,
    );
  }

  /// Returns chunk keys whose secondary string index [indexName] matches
  /// [prefix] or `[min, max]` in ascending `(value, key)` order via O(log N +
  /// K) binary search.
  List<String> queryStringIndex(
    String indexName, {
    String? prefix,
    String? min,
    String? max,
    bool includeMin = true,
    bool includeMax = true,
    int? limit,
  }) {
    _ensureOpen();
    return _state.indexes.queryString(
      indexName,
      prefix: prefix,
      min: min,
      max: max,
      includeMin: includeMin,
      includeMax: includeMax,
      limit: limit,
    );
  }

  /// Whether this container handle has been closed.
  bool get isClosed => _closed;

  /// Description of mid-WAL corruption detected by a read-only open, or
  /// `null` if the WAL is intact.
  ///
  /// Writable opens refuse such containers with [WalPackCorruptException]
  /// instead of truncating committed frames; a read-only open serves the
  /// intact prefix and reports the damage here.
  String? get walCorruption => _state.walCorruption;

  /// Returns `true` if `options.compactionPolicy` recommends compacting now.
  bool get shouldCompact {
    final policy = _options.compactionPolicy;
    return policy.enabled && policy.shouldCompact(stats);
  }

  /// Live storage and sequence statistics for this container.
  WalPackStats get stats {
    _ensureOpen();
    return _state.buildStats();
  }

  /// Returns `true` if chunk [key] currently exists in the live index.
  bool containsChunk(String key) {
    _ensureOpen();
    return _state.chunks.containsKey(key);
  }

  /// Returns the [ChunkMeta] for [key], or `null` if absent.
  ChunkMeta? chunkMeta(String key) {
    _ensureOpen();
    return _state.chunks[key];
  }

  /// Reads and decompresses chunk [key], returning `null` if absent.
  ///
  /// The returned bytes are always a read-only view (copy them to mutate).
  /// When `options.readCacheBytes > 0`, cache hits are served without
  /// acquiring file locks or touching storage. Otherwise only the chunk range
  /// is read (`verifyChecksumOnRead` controls CRC32-C checks).
  Future<Uint8List?> readChunk(String key) {
    final cache = _readCache;
    if (cache != null &&
        !_closed &&
        _poisonedError == null &&
        !_needsReadRevalidation &&
        _rwLock.canReadImmediately) {
      final cached = cache.get(key);
      if (cached != null) {
        return Future<Uint8List?>.value(cached);
      }
    }
    return _withReadAccess(() {
      _ensureOpen();
      final meta = _state.chunks[key];
      if (meta == null && !_needsReadRevalidation) {
        return Future<Uint8List?>.value();
      }
      // Transient-handle backends (or handles with a pending reload after
      // ENOENT / failed copy) must revalidate before serving cached bytes.
      if (meta != null && cache != null && !_needsReadRevalidation) {
        final cached = cache.get(key);
        if (cached != null) {
          return Future<Uint8List?>.value(cached);
        }
      }
      return _lockStrategy.withSharedLock(() async {
        await _revalidateForReadLocked();
        final current = _state.chunks[key];
        if (current == null) {
          return null;
        }
        if (cache != null) {
          final cached = cache.get(key);
          if (cached != null) {
            return cached;
          }
        }
        final raw = await readAndDecodeChunk(
          backend: _backend,
          codecs: _codecs,
          limits: _options.limits,
          verifyChecksumOnRead: _options.verifyChecksumOnRead,
          meta: current,
        );
        return cache != null ? cache.put(key, raw) : raw.asUnmodifiableView();
      });
    });
  }

  /// Batch-reads and decodes multiple chunks identified by [keys] under a
  /// single shared lock acquisition, sorting reads by file offset and
  /// coalescing nearby chunks into contiguous disk reads.
  ///
  /// Missing keys are omitted from the returned map. Duplicate keys are
  /// deduplicated automatically.
  Future<Map<String, Uint8List>> readChunks(Iterable<String> keys) =>
      _withReadAccess(() => _readSelectedChunksLocked(() => keys));

  /// Finds keys starting with [prefix] via binary search and batch-reads their
  /// decoded payloads in a single coalesced pass.
  ///
  /// Pass the last key of the previous page as [startAfter] to paginate with
  /// bounded memory.
  Future<Map<String, Uint8List>> readPrefix(
    String prefix, {
    int? limit,
    String? startAfter,
  }) => _withReadAccess(
    () => _readSelectedChunksLocked(
      () => _prefixKeys(prefix, limit: limit, startAfter: startAfter),
    ),
  );

  /// Finds keys within `[start, end)` via binary search and batch-reads their
  /// decoded payloads in a single coalesced pass.
  Future<Map<String, Uint8List>> readRange({
    String? start,
    String? end,
    bool includeStart = true,
    bool includeEnd = false,
    int? limit,
  }) => _withReadAccess(
    () => _readSelectedChunksLocked(
      () => _state.sortedKeys.keysInRange(
        start: start,
        end: end,
        includeStart: includeStart,
        includeEnd: includeEnd,
        limit: limit,
      ),
    ),
  );

  /// Queries secondary integer index [indexName] via binary search and
  /// batch-reads matching chunks in a single coalesced pass.
  Future<Map<String, Uint8List>> readIntIndex(
    String indexName, {
    int? min,
    int? max,
    bool includeMin = true,
    bool includeMax = true,
    int? limit,
  }) => _withReadAccess(
    () => _readSelectedChunksLocked(
      () => _state.indexes.queryInt(
        indexName,
        min: min,
        max: max,
        includeMin: includeMin,
        includeMax: includeMax,
        limit: limit,
      ),
    ),
  );

  /// Queries secondary string index [indexName] via binary search and
  /// batch-reads matching chunks in a single coalesced pass.
  Future<Map<String, Uint8List>> readStringIndex(
    String indexName, {
    String? prefix,
    String? min,
    String? max,
    bool includeMin = true,
    bool includeMax = true,
    int? limit,
  }) => _withReadAccess(
    () => _readSelectedChunksLocked(
      () => _state.indexes.queryString(
        indexName,
        prefix: prefix,
        min: min,
        max: max,
        includeMin: includeMin,
        includeMax: includeMax,
        limit: limit,
      ),
    ),
  );

  Future<Map<String, Uint8List>> _readSelectedChunksLocked(
    Iterable<String> Function() selectKeys,
  ) async {
    _ensureOpen();
    final cache = _readCache;
    final result = <String, Uint8List>{};
    final orderedKeys = <String>[];
    final misses = <ChunkMeta>[];

    void resolve(Iterable<String> keys) {
      result.clear();
      orderedKeys.clear();
      misses.clear();
      final seen = <String>{};
      for (final key in keys) {
        if (!seen.add(key)) {
          continue;
        }
        final meta = _state.chunks[key];
        if (meta == null) {
          continue;
        }
        orderedKeys.add(key);
        if (cache != null) {
          final cached = cache.get(key);
          if (cached != null) {
            result[key] = cached;
            continue;
          }
        }
        misses.add(meta);
      }
    }

    final initialKeys = selectKeys().toList(growable: false);
    resolve(initialKeys);

    // If every requested key hit cache, serve without acquiring OS locks.
    // On transient handles, if any key was missing (or the selection was
    // empty), revalidate under a shared lock so newly added peer keys and
    // compactions are observed atomically without mixing generations.
    final needsMissingRevalidation =
        _readsMustRevalidate &&
        (initialKeys.isEmpty ||
            orderedKeys.length < initialKeys.toSet().length);
    if (misses.isEmpty && !needsMissingRevalidation && !_pendingFullReload) {
      return result;
    }

    await _lockStrategy.withSharedLock(() async {
      if (_needsReadRevalidation) {
        final epochBefore = _state.epoch;
        await _revalidateForReadLocked();
        if (epochBefore != _state.epoch) {
          // State changed (peer append, compaction, or external replacement):
          // re-evaluate selection and rebuild from the new state so no stale
          // cache hits or offsets are ever mixed across snapshots.
          resolve(selectKeys());
        }
      }
      if (misses.isEmpty) {
        return;
      }
      await readChunksCoalesced(
        backend: _backend,
        codecs: _codecs,
        limits: _options.limits,
        verifyChecksumOnRead: _options.verifyChecksumOnRead,
        misses: misses,
        result: result,
        cache: cache,
      );
    });

    if (orderedKeys.length <= 1) {
      return result;
    }
    return <String, Uint8List>{
      for (final key in orderedKeys) key: result[key]!,
    };
  }

  /// Reads chunk [key] and decodes it via [decode] using a `pro_binary`
  /// [BinaryReader], returning `null` if [key] does not exist.
  Future<T?> readChunkWith<T>(
    String key,
    T Function(BinaryReader reader) decode,
  ) {
    final cache = _readCache;
    if (cache != null &&
        !_closed &&
        _poisonedError == null &&
        !_needsReadRevalidation &&
        _rwLock.canReadImmediately) {
      final cached = cache.get(key);
      if (cached != null) {
        try {
          return Future<T?>.value(decode(BinaryReader(cached)));
        } on Object catch (error, stack) {
          return Future<T?>.error(error, stack);
        }
      }
    }
    return _withReadAccess(() {
      _ensureOpen();
      final meta = _state.chunks[key];
      if (meta == null && !_needsReadRevalidation) {
        return Future<T?>.value();
      }
      // Transient-handle backends (or pending reloads) must revalidate first.
      if (meta != null && cache != null && !_needsReadRevalidation) {
        final cached = cache.get(key);
        if (cached != null) {
          return Future<T?>.value(decode(BinaryReader(cached)));
        }
      }
      return _lockStrategy.withSharedLock(() async {
        await _revalidateForReadLocked();
        final current = _state.chunks[key];
        if (current == null) {
          return null;
        }
        if (cache != null) {
          final cached = cache.get(key);
          if (cached != null) {
            return decode(BinaryReader(cached));
          }
        }
        final raw = await readAndDecodeChunk(
          backend: _backend,
          codecs: _codecs,
          limits: _options.limits,
          verifyChecksumOnRead: _options.verifyChecksumOnRead,
          meta: current,
        );
        final bytes = cache != null ? cache.put(key, raw) : raw;
        return decode(BinaryReader(bytes));
      });
    });
  }

  /// Reads the raw stored (possibly compressed) bytes of chunk [key] along with
  /// its [ChunkMeta] without decompressing, or `null` if absent.
  Future<({ChunkMeta meta, Uint8List storedBytes})?> readChunkRaw(String key) =>
      _withReadAccess(() {
        _ensureOpen();
        final meta = _state.chunks[key];
        if (meta == null && !_needsReadRevalidation) {
          return Future<({ChunkMeta meta, Uint8List storedBytes})?>.value();
        }
        return _lockStrategy.withSharedLock(() async {
          await _revalidateForReadLocked();
          final current = _state.chunks[key];
          if (current == null) {
            return null;
          }
          final stored = current.storedLength == 0
              ? Uint8List(0)
              : await _backend.readAt(current.offset, current.storedLength);
          if (_options.verifyChecksumOnRead) {
            final computed = crc32c(stored);
            if (computed != current.payloadCrc32) {
              throw WalPackCorruptException(
                'Chunk "$key" CRC32-C mismatch: '
                'stored=0x${current.payloadCrc32.toRadixString(16)}, '
                'computed=0x${computed.toRadixString(16)}',
              );
            }
          }
          return (meta: current, storedBytes: stored.asUnmodifiableView());
        });
      });

  /// Returns WAL frame index metadata filtered by optional `(afterSeq, toSeq]`.
  Future<List<WalFrame>> readWalFrames({int? afterSeq, int? toSeq}) =>
      _withReadAccess(() async {
        _ensureOpen();
        if (_needsReadRevalidation) {
          await _lockStrategy.withSharedLock(_revalidateForReadLocked);
        }
        final result = <WalFrame>[];
        for (final frame in _state.walFrames) {
          if (afterSeq != null && frame.seq <= afterSeq) {
            continue;
          }
          if (toSeq != null && frame.seq > toSeq) {
            break;
          }
          result.add(frame);
        }
        return List<WalFrame>.unmodifiable(result);
      });

  /// Reads and decodes all WAL operations whose sequence numbers fall within
  /// `(afterSeq, toSeq]`.
  Future<List<WalOp>> readOps({int? afterSeq, int? toSeq}) =>
      _withReadAccess(() {
        _ensureOpen();
        return _lockStrategy.withSharedLock(() async {
          await _revalidateForReadLocked();
          final result = <WalOp>[];
          for (final frame in _state.walFrames) {
            if (afterSeq != null && frame.seq <= afterSeq) {
              continue;
            }
            if (toSeq != null && frame.seq > toSeq) {
              break;
            }
            for (final opMeta in frame.ops) {
              if (opMeta.rawLength > _options.limits.maxChunkRawBytes) {
                throw WalPackCorruptException(
                  'WAL op rawLength (${opMeta.rawLength}) exceeds '
                  'maxChunkRawBytes (${_options.limits.maxChunkRawBytes})',
                );
              }
              final stored = opMeta.storedLength == 0
                  ? Uint8List(0)
                  : await _backend.readAt(
                      opMeta.fileOffset,
                      opMeta.storedLength,
                    );
              if (_options.verifyChecksumOnRead) {
                final computed = crc32c(stored);
                if (computed != opMeta.payloadCrc32) {
                  throw WalPackCorruptException(
                    'WAL op in seq ${frame.seq} CRC32-C mismatch: '
                    'stored=0x${opMeta.payloadCrc32.toRadixString(16)}, '
                    'computed=0x${computed.toRadixString(16)}',
                  );
                }
              }
              final raw = _codecs
                  .require(opMeta.codecId)
                  .decode(stored, opMeta.rawLength);
              result.add(
                WalOp(
                  seq: frame.seq,
                  opType: opMeta.opType,
                  flags: opMeta.flags,
                  payload: raw.asUnmodifiableView(),
                ),
              );
            }
          }
          return List<WalOp>.unmodifiable(result);
        });
      });

  /// Flushes any buffered writes to durable storage.
  ///
  /// Useful when `WalPackOptions.flushOnCommit` is `false` (batching multiple
  /// commits without per-commit `fsync`) and the caller wants an explicit
  /// durability barrier.
  Future<void> flush() => _rwLock.write(() async {
    _ensureOpen();
    _ensureWritable();
    if (!_hasUnflushedWrites) {
      return;
    }
    await _lockStrategy.withExclusiveLock(() async {
      if (!_hasUnflushedWrites) {
        return;
      }
      if (_backend case final PathIdentityStorageBackend pathBackend) {
        final status = await pathBackend.checkPathIdentity();
        if (status == .missing) {
          _pendingFullReload = true;
          throw WalPackNotFoundException(_path ?? '<container>');
        }
        if (status == .inodeChanged || status == .sameInodeModified) {
          final prevSeq = _state.lastSeq;
          final syncOutcome = await _syncLocked(
            forceReopen: status == .inodeChanged,
          );
          if (_hasCrossProcessLocks &&
              lockStateNeedsSync(_lockStrategy, _state.superblock)) {
            writeLockStateForSuperblock(_lockStrategy, _state.superblock);
            _observedLockState = _stateLockSnapshot();
          }
          if (syncOutcome is SyncCompacted) {
            if (syncOutcome.wasReplaced || _state.lastSeq < prevSeq) {
              throw WalPackConflictException(
                attempts: 1,
                expectedSeq: prevSeq,
                actualSeq: _state.lastSeq,
              );
            }
            // A cooperating peer monotonically compacted this container
            // (including our committed writes up through `prevSeq`) and
            // already flushed the new snapshot and directory entry.
            return;
          }
        }
      }
      if (_hasUnflushedWrites) {
        await _backend.flush();
        _hasUnflushedWrites = false;
      }
    });
  });

  /// Executes an atomic transaction built by [build] and appends a single
  /// CRC32-C-protected `CommitFrame` to the WAL tail.
  ///
  /// When [expectedSeq] is provided, performs Optimistic Concurrency Control
  /// (OCC): if external processes or handles committed or compacted since
  /// [expectedSeq], returns [CommitConflict] after syncing local state without
  /// writing anything.
  ///
  /// [build] must be synchronous: an `async` callback is rejected with
  /// [ArgumentError], and builder calls made after it returned throw
  /// [StateError]. Throws [ArgumentError] before writing anything if the
  /// encoded frame would exceed `limits.maxFramePayloadBytes`,
  /// `limits.maxIndexHeaderBytes`, or `limits.maxEntryCount`.
  ///
  /// Uncompressed payloads larger than 4 KiB passed to the builder are
  /// borrowed zero-copy: do not modify them until the returned future
  /// completes. Small payloads (`<= 4 KiB`) are copied automatically.
  ///
  /// If `options.compactionPolicy` triggers after this commit, compaction runs
  /// automatically before returning. A failure of that compaction does not
  /// fail the (already durable) commit; it is reported via
  /// [CommitCommitted.autoCompactionError].
  Future<CommitResult> commit(
    void Function(CommitBuilder tx) build, {
    int? expectedSeq,
    bool? flush,
  }) => _commitInternal(build, expectedSeq: expectedSeq, flush: flush);

  Future<CommitResult> _commitInternal(
    void Function(CommitBuilder tx) build, {
    int? expectedSeq,
    int? expectedGeneration,
    int? expectedEpoch,
    bool? flush,
  }) => _executeCommit(
    expectedSeq: expectedSeq,
    expectedGeneration: expectedGeneration,
    expectedEpoch: expectedEpoch,
    flush: flush,
    buildFrame: (nextSeq, offset) {
      final tx = CommitBuilder(
        codecs: _codecs,
        defaultCodecId: _options.defaultCodecId,
        minCompressBytes: _options.minCompressBytes,
        writerPool: _writerPool,
        existingKeyLookup: _state.chunks.containsKey,
        existingMetaLookup: (key) => _state.chunks[key],
        existingIndexLookup: _state.indexes.indexForChunk,
        liveKeysInRange:
            ({start, end, includeStart = true, includeEnd = false}) =>
                _state.sortedKeys.keysInRange(
                  start: start,
                  end: end,
                  includeStart: includeStart,
                  includeEnd: includeEnd,
                ),
        limits: _options.limits,
        webSafeIntegers: _options.webSafeIntegers,
        computeContentHash: _options.computeContentHash,
      );
      try {
        runSyncBuilderCallback(build, tx, 'build');
      } finally {
        tx.seal();
      }
      if (tx.isEmpty) {
        return null;
      }
      return buildCommitFrameSegments(
        seq: nextSeq,
        fileOffset: offset,
        ops: tx.pendingOps,
        puts: tx.pendingPuts.values.toList(growable: false),
        deletes: tx.pendingDeletes.toList(growable: false),
        writerPool: _writerPool,
        limits: _options.limits,
      );
    },
  );

  Future<CommitResult> _executeCommit({
    required int? expectedSeq,
    required bool? flush,
    required EncodedCommitFrame? Function(int nextSeq, int offset) buildFrame,
    int? expectedGeneration,
    int? expectedEpoch,
  }) => _rwLock.write(() {
    _ensureOpen();
    _ensureWritable();

    return _lockStrategy.withExclusiveLock<CommitResult>(() async {
      final previousSeq = _state.lastSeq;
      if (_shouldSyncExternalChanges) {
        final syncOutcome = await _syncLocked();
        if (_hasCrossProcessLocks &&
            lockStateNeedsSync(_lockStrategy, _state.superblock)) {
          writeLockStateForSuperblock(_lockStrategy, _state.superblock);
          _observedLockState = _stateLockSnapshot();
        }
        switch (syncOutcome) {
          case SyncCompacted(:final wasReplaced):
            if (expectedSeq != null ||
                expectedGeneration != null ||
                expectedEpoch != null) {
              return CommitConflict(
                expectedSeq: expectedSeq ?? previousSeq,
                actualSeq: _state.lastSeq,
                missingFrames: const [],
                wasCompacted: true,
                wasReplaced: wasReplaced,
              );
            }
          case SyncAppended(:final frames):
            if (expectedSeq != null && _state.lastSeq != expectedSeq) {
              final missing = expectedSeq >= previousSeq
                  ? frames
                  : _state.walFrames.where((f) => f.seq > expectedSeq).toList();
              return CommitConflict(
                expectedSeq: expectedSeq,
                actualSeq: _state.lastSeq,
                missingFrames: List<WalFrame>.unmodifiable(missing),
                wasCompacted: false,
              );
            }
          case SyncUpToDate():
            break;
        }
      }

      if (expectedGeneration != null &&
          expectedGeneration != _state.superblock.generation) {
        return CommitConflict(
          expectedSeq: expectedSeq ?? _state.lastSeq,
          actualSeq: _state.lastSeq,
          missingFrames: const [],
          wasCompacted: true,
        );
      }

      if (expectedEpoch != null && expectedEpoch != _state.epoch) {
        return CommitConflict(
          expectedSeq: expectedSeq ?? _state.lastSeq,
          actualSeq: _state.lastSeq,
          missingFrames: const [],
          wasCompacted: true,
          wasReplaced: true,
        );
      }

      if (expectedSeq != null && expectedSeq != _state.lastSeq) {
        final missing = expectedSeq >= _state.superblock.baseSeq
            ? _state.walFrames.where((f) => f.seq > expectedSeq).toList()
            : const <WalFrame>[];
        return CommitConflict(
          expectedSeq: expectedSeq,
          actualSeq: _state.lastSeq,
          missingFrames: List<WalFrame>.unmodifiable(missing),
          wasCompacted: expectedSeq < _state.superblock.baseSeq,
        );
      }

      final nextSeq = _state.lastSeq + 1;
      final encoded = buildFrame(nextSeq, _state.walEndOffset);
      if (encoded == null) {
        if ((flush ?? _options.flushOnCommit) && _hasUnflushedWrites) {
          await _backend.flush();
          _hasUnflushedWrites = false;
        }
        return CommitNoOp(seq: _state.lastSeq);
      }

      var projectedCount = _state.chunks.length;
      for (final key in encoded.frame.deletedKeys) {
        if (_state.chunks.containsKey(key)) {
          projectedCount--;
        }
      }
      for (final put in encoded.frame.putChunks) {
        if (!_state.chunks.containsKey(put.key)) {
          projectedCount++;
        }
      }
      if (projectedCount > _options.limits.maxEntryCount) {
        throw ArgumentError(
          'Commit would result in $projectedCount live chunks, exceeding '
          'maxEntryCount (${_options.limits.maxEntryCount})',
        );
      }

      await _quarantinePendingSealedTailLocked();

      final newEndOffset = _state.walEndOffset + encoded.totalBytes;
      final hadUntruncatedTorn =
          _state.untruncatedTornBytes > 0 || _needsTailTruncate;
      try {
        await _backend.writeSegmentsAt(_state.walEndOffset, encoded.segments);
        // Re-verify borrowed > 4 KiB buffers after async write so mutation
        // across `await` gaps is caught and rolled back before flush.
        encoded.verifyBorrowedPayloads?.call();
        if (hadUntruncatedTorn) {
          final currentLen = await _backend.length();
          if (currentLen > newEndOffset) {
            await _backend.truncate(newEndOffset);
          }
          _needsTailTruncate = false;
        }
        if (flush ?? _options.flushOnCommit) {
          await _backend.flush();
          _hasUnflushedWrites = false;
        } else {
          _hasUnflushedWrites = true;
        }
      } on Object {
        try {
          await _backend.truncate(_state.walEndOffset);
          _needsTailTruncate = false;
          if (_state.untruncatedTornBytes > 0) {
            _state.recoveredTornBytes += _state.untruncatedTornBytes;
            _state.untruncatedTornBytes = 0;
            _state.untruncatedSealedTornSeq = null;
            _knownTornTailOffset = null;
            _knownTornTailFileLength = null;
          }
        } on Object {
          _needsTailTruncate = true;
        }
        rethrow;
      }

      if (_state.untruncatedTornBytes > 0) {
        _state.recoveredTornBytes += _state.untruncatedTornBytes;
        _state.untruncatedTornBytes = 0;
        _state.untruncatedSealedTornSeq = null;
        _knownTornTailOffset = null;
        _knownTornTailFileLength = null;
      }

      _state.applyFrame(encoded.frame, onKeyInvalidated: _readCache?.remove);
      _state.walEndOffset = newEndOffset;

      if (shouldCompact) {
        try {
          await _compactLocked();
        } on Object catch (error) {
          return CommitCommitted(
            seq: nextSeq,
            frameBytes: encoded.totalBytes,
            frame: encoded.frame,
            autoCompactionError: error,
          );
        }
      }
      return CommitCommitted(
        seq: nextSeq,
        frameBytes: encoded.totalBytes,
        frame: encoded.frame,
      );
    });
  });

  /// Convenience helper to commit a single chunk put.
  ///
  /// Uncompressed payloads larger than 4 KiB are written zero-copy: do not
  /// modify [data] until the returned future completes. Small payloads
  /// (`<= 4 KiB`) are copied automatically. With [skipIfUnchanged], returns
  /// [CommitNoOp] without writing when the stored chunk is already identical
  /// (see [CommitBuilder.putChunk]).
  Future<CommitResult> putChunk(
    String key,
    Uint8List data, {
    int? codecId,
    int kind = chunkKindData,
    int flags = 0,
    Map<String, int>? intIndexes,
    Map<String, String>? stringIndexes,
    int? expectedSeq,
    bool? flush,
    bool skipIfUnchanged = false,
  }) => Future<CommitResult>.sync(() {
    _ensureOpen();
    _ensureWritable();
    if (skipIfUnchanged) {
      return commit(
        (tx) => tx.putChunk(
          key,
          data,
          codecId: codecId,
          kind: kind,
          flags: flags,
          intIndexes: intIndexes,
          stringIndexes: stringIndexes,
          skipIfUnchanged: true,
        ),
        expectedSeq: expectedSeq,
        flush: flush,
      );
    }
    final pending = encodeChunkPut(
      key: key,
      data: data,
      codecId: codecId,
      defaultCodecId: _options.defaultCodecId,
      kind: kind,
      flags: flags,
      minCompressBytes: _options.minCompressBytes,
      codecs: _codecs,
      limits: _options.limits,
      intIndexes: intIndexes,
      stringIndexes: stringIndexes,
      webSafeIntegers: _options.webSafeIntegers,
      computeContentHash: _options.computeContentHash,
    );
    return _executeCommit(
      expectedSeq: expectedSeq,
      flush: flush,
      buildFrame: (nextSeq, offset) => buildCommitFrameSegments(
        seq: nextSeq,
        fileOffset: offset,
        ops: const [],
        puts: [pending],
        deletes: const [],
        writerPool: _writerPool,
        limits: _options.limits,
      ),
    );
  });

  /// Convenience helper to commit a single chunk encoded with `pro_binary`.
  Future<CommitResult> putChunkWith(
    String key,
    void Function(BinaryWriter writer) encode, {
    int? codecId,
    int kind = chunkKindData,
    int flags = 0,
    int initialBufferSize = 1024,
    Map<String, int>? intIndexes,
    Map<String, String>? stringIndexes,
    int? expectedSeq,
    bool? flush,
    bool skipIfUnchanged = false,
  }) => Future<CommitResult>.sync(() {
    _ensureOpen();
    _ensureWritable();
    if (skipIfUnchanged) {
      return commit(
        (tx) => tx.putChunkWith(
          key,
          encode,
          codecId: codecId,
          kind: kind,
          flags: flags,
          initialBufferSize: initialBufferSize,
          intIndexes: intIndexes,
          stringIndexes: stringIndexes,
          skipIfUnchanged: true,
        ),
        expectedSeq: expectedSeq,
        flush: flush,
      );
    }
    final writer = _writerPool.acquireInstance(initialBufferSize);
    final Uint8List raw;
    try {
      runSyncBuilderCallback(encode, writer, 'encode');
      raw = writer.takeBytes(copy: true);
    } finally {
      _writerPool.releaseInstance(writer);
    }
    return putChunk(
      key,
      raw,
      codecId: codecId,
      kind: kind,
      flags: flags,
      intIndexes: intIndexes,
      stringIndexes: stringIndexes,
      expectedSeq: expectedSeq,
      flush: flush,
    );
  });

  /// Convenience helper to commit a single chunk deletion.
  Future<CommitResult> deleteChunk(
    String key, {
    int? expectedSeq,
    bool? flush,
  }) => commit(
    (tx) => tx.deleteChunk(key),
    expectedSeq: expectedSeq,
    flush: flush,
  );

  /// Convenience helper to append a single WAL operation using the zero-builder
  /// fast path.
  ///
  /// Uncompressed payloads larger than 4 KiB are written zero-copy: do not
  /// modify [payload] until the returned future completes. Small payloads
  /// (`<= 4 KiB`) are copied automatically.
  Future<CommitResult> appendOp({
    required int opType,
    required Uint8List payload,
    int flags = 0,
    int codecId = codecIdNone,
    int? expectedSeq,
    bool? flush,
  }) => Future<CommitResult>.sync(() {
    _ensureOpen();
    _ensureWritable();
    final pending = encodeOpWrite(
      opType: opType,
      payload: payload,
      flags: flags,
      codecId: codecId,
      minCompressBytes: _options.minCompressBytes,
      codecs: _codecs,
      limits: _options.limits,
    );
    return _executeCommit(
      expectedSeq: expectedSeq,
      flush: flush,
      buildFrame: (nextSeq, offset) => buildSingleOpFrameBytes(
        seq: nextSeq,
        fileOffset: offset,
        opType: pending.opType,
        flags: pending.flags,
        codecId: pending.codecId,
        rawLength: pending.rawLength,
        storedBytes: pending.storedBytes,
        payloadCrc32: pending.payloadCrc32,
        writerPool: _writerPool,
        limits: _options.limits,
      ),
    );
  });

  /// Convenience helper to append a single WAL operation encoded via
  /// `pro_binary` using the zero-builder fast path.
  Future<CommitResult> appendOpWith({
    required int opType,
    required void Function(BinaryWriter writer) encode,
    int flags = 0,
    int codecId = codecIdNone,
    int initialBufferSize = 256,
    int? expectedSeq,
    bool? flush,
  }) => Future<CommitResult>.sync(() {
    _ensureOpen();
    _ensureWritable();
    RangeError.checkValueInInterval(opType, 0, 65535, 'opType');
    RangeError.checkValueInInterval(flags, 0, 255, 'flags');
    final writer = _writerPool.acquireInstance(initialBufferSize);
    final Uint8List raw;
    try {
      runSyncBuilderCallback(encode, writer, 'encode');
      raw = writer.takeBytes(copy: true);
    } finally {
      _writerPool.releaseInstance(writer);
    }
    return appendOp(
      opType: opType,
      payload: raw,
      flags: flags,
      codecId: codecId,
      expectedSeq: expectedSeq,
      flush: flush,
    );
  });

  /// Runs an optimistic read-modify-write transaction, retrying on
  /// [CommitConflict].
  ///
  /// Each attempt syncs with other processes, records [lastSeq], awaits
  /// [read] (which may read chunks asynchronously), then commits what [write]
  /// queues for that value with that `expectedSeq`. If another writer
  /// committed or compacted in between, the attempt is retried with fresh
  /// state. A [write] that queues nothing returns [CommitNoOp].
  ///
  /// Throws [WalPackConflictException] after [maxAttempts] conflicts.
  Future<CommitResult> commitWithRetry<T>(
    Future<T> Function() read,
    void Function(CommitBuilder tx, T value) write, {
    int maxAttempts = 5,
    bool? flush,
  }) async {
    RangeError.checkValueInInterval(maxAttempts, 1, 1 << 30, 'maxAttempts');
    for (var attempt = 1; ; attempt++) {
      _ensureOpen();
      _ensureWritable();
      if (_shouldSyncExternalChanges) {
        await sync();
      }
      final seq = _state.lastSeq;
      final gen = _state.superblock.generation;
      final epoch = _state.epoch;
      final value = await read();
      final result = await _commitInternal(
        (tx) => write(tx, value),
        expectedSeq: seq,
        expectedGeneration: gen,
        expectedEpoch: epoch,
        flush: flush,
      );
      if (result is! CommitConflict) {
        return result;
      }
      if (attempt >= maxAttempts) {
        throw WalPackConflictException(
          attempts: attempt,
          expectedSeq: result.expectedSeq,
          actualSeq: result.actualSeq,
        );
      }
    }
  }

  /// Writes a consistent, self-contained copy of the committed container to
  /// [destination] (replacing its contents) and flushes it.
  ///
  /// Runs under a shared lock after syncing with other processes, so the copy
  /// never contains a half-written frame. On a read-only handle that detected
  /// [walCorruption], the copy contains only the intact prefix, which makes
  /// this a salvage tool. See also `backupToFile` in `walpack_io`.
  Future<void> copyTo(StorageBackend destination) {
    final mustSync = _shouldSyncExternalChanges;
    Future<void> action() {
      _ensureOpen();
      if (identical(destination, _backend)) {
        throw ArgumentError.value(
          destination,
          'destination',
          'Cannot copy a container onto its own backend',
        );
      }
      return _lockStrategy.withSharedLock(() async {
        if (mustSync) {
          await _syncLocked();
        }
        await destination.truncate(0);
        var pos = 0;
        final endOffset = _state.walEndOffset;
        while (pos < endOffset) {
          final remaining = endOffset - pos;
          final take = remaining > _copyBufferBytes
              ? _copyBufferBytes
              : remaining;
          final bytes = await _backend.readAt(pos, take);
          await destination.writeSegmentsAt(pos, [bytes]);
          pos += take;
        }
        await destination.flush();
      });
    }

    return mustSync ? _rwLock.write(action) : _rwLock.read(action);
  }

  /// Returns a consistent copy of the committed container as bytes, ready for
  /// `WalPack.inMemory(initialBytes: ...)`, downloads, or Web persistence
  /// (IndexedDB / OPFS).
  Future<Uint8List> exportBytes() async {
    _ensureOpen();
    final memory = MemoryStorageBackend(
      initialCapacity: _state.walEndOffset < superblockSize
          ? superblockSize
          : _state.walEndOffset,
    );
    await copyTo(memory);
    return memory.toBytes();
  }

  /// Watches for changes committed by other processes or external file
  /// replacements and emits every [SyncAppended] / [SyncCompacted] (never
  /// [SyncUpToDate]), including external changes observed during explicit
  /// [sync], [commit], [compact], or read revalidations on this handle.
  ///
  /// When [useFileSystemEvents] is `true` (default) and the underlying backend
  /// implements [WatchableStorageBackend], OS filesystem events (`inotify` /
  /// `FSEvents` / `ReadDirectoryChangesW`) wake the watcher immediately while
  /// [interval] serves as a fallback polling cadence. Burst events are
  /// coalesced without losing trailing updates.
  ///
  /// When [ignoreMissing] is `true` (default), transient `ENOENT` windows (such
  /// as `rm -f` followed by recreating the container) do not emit stream
  /// errors; once the replacement appears, `SyncCompacted(wasReplaced: true)`
  /// is emitted. All other sync errors are delivered as stream errors.
  Stream<SyncResult> watch({
    Duration interval = const Duration(milliseconds: 250),
    bool ignoreMissing = true,
    bool useFileSystemEvents = true,
  }) {
    if (interval <= Duration.zero) {
      throw ArgumentError.value(interval, 'interval', 'Must be positive');
    }
    _ensureOpen();
    Timer? timer;
    StreamSubscription<void>? fsSub;
    var busy = false;
    var pendingTick = false;
    var paused = false;
    late final StreamController<SyncResult> controller;

    void stop() {
      paused = true;
      timer?.cancel();
      timer = null;
      fsSub?.pause();
    }

    void cancelAll() {
      paused = true;
      timer?.cancel();
      timer = null;
      if (fsSub != null) {
        unawaited(fsSub!.cancel());
        fsSub = null;
      }
    }

    Future<void> tick() async {
      if (controller.isClosed || paused) {
        return;
      }
      if (busy) {
        pendingTick = true;
        return;
      }
      busy = true;
      try {
        do {
          pendingTick = false;
          if (controller.isClosed || paused) {
            break;
          }
          try {
            await _syncInternal(fromWatch: true);
          } on WalPackClosedException {
            cancelAll();
            await controller.close();
            break;
          } on WalPackNotFoundException catch (error, stack) {
            if (!ignoreMissing && !controller.isClosed) {
              controller.addError(error, stack);
            }
          } on Object catch (error, stack) {
            if (!controller.isClosed) {
              controller.addError(error, stack);
            }
          }
        } while (pendingTick && !controller.isClosed && !paused);
      } finally {
        busy = false;
      }
    }

    void start() {
      paused = false;
      timer ??= Timer.periodic(interval, (_) => unawaited(tick()));
      if (useFileSystemEvents) {
        final existingSub = fsSub;
        if (existingSub != null) {
          existingSub.resume();
        } else if (_backend case final WatchableStorageBackend watchable) {
          final eventStream = watchable.watchPathEvents();
          if (eventStream != null) {
            fsSub = eventStream.listen(
              (_) => unawaited(tick()),
              onError: (_) {
                // Fall back to periodic timer on watcher stream errors.
              },
            );
          }
        }
      }
    }

    controller = StreamController<SyncResult>(
      onListen: () {
        if (_closed) {
          unawaited(controller.close());
          return;
        }
        _watchers[controller] = cancelAll;
        start();
      },
      onPause: stop,
      onResume: start,
      onCancel: () {
        cancelAll();
        _watchers.remove(controller);
      },
    );
    return controller.stream;
  }

  /// Synchronizes this open handle with external commits or compactions written
  /// by other processes or handles.
  ///
  /// When external commits appended only WAL frames, performs an incremental
  /// tail seek without reloading the Base Snapshot ([SyncAppended]).
  /// When an external process replaced the file via `compact()`, reloads the
  /// new Base Snapshot cleanly ([SyncCompacted]).
  ///
  /// Set [forceReopen] to `true` to bypass lock-generation checks and always
  /// reopen and re-inspect the file header on disk.
  Future<SyncResult> sync({bool forceReopen = false}) =>
      _syncInternal(forceReopen: forceReopen);

  Future<SyncResult> _syncInternal({
    bool forceReopen = false,
    bool fromWatch = false,
  }) => _rwLock.write(() {
    _ensureOpen();
    return _lockStrategy.withSharedLock(
      () => _syncLocked(forceReopen: forceReopen, fromWatch: fromWatch),
    );
  });

  /// Rebuilds the container using Copy-on-Write (`atomicReplace`), reclaiming
  /// space from overwritten/deleted chunks and compacted WAL frames while
  /// advancing [generation].
  ///
  /// Optionally transforms snapshot chunks via [rewrite] or retains WAL
  /// operations newer than [retainOpsAfterSeq] in the compacted WAL tail.
  ///
  /// When [expectedSeq] or [expectedContainerId] is provided, checks those
  /// expectations under the exclusive lock right after syncing and throws
  /// [WalPackConflictException] before building the temp snapshot if another
  /// writer appended or replaced the container.
  Future<WalPackStats> compact({
    void Function(CompactBuilder builder)? rewrite,
    int? retainOpsAfterSeq,
    int? expectedSeq,
    WalPackId? expectedContainerId,
  }) => _rwLock.write(() {
    _ensureOpen();
    _ensureWritable();
    return _lockStrategy.withExclusiveLock(() async {
      if (_shouldSyncExternalChanges) {
        await _syncLocked(forceReopen: true);
        if (_hasCrossProcessLocks &&
            lockStateNeedsSync(_lockStrategy, _state.superblock)) {
          writeLockStateForSuperblock(_lockStrategy, _state.superblock);
          _observedLockState = _stateLockSnapshot();
        }
      }
      if ((expectedContainerId != null &&
              _state.superblock.containerId != expectedContainerId) ||
          (expectedSeq != null && _state.lastSeq != expectedSeq)) {
        throw WalPackConflictException(
          attempts: 1,
          expectedSeq: expectedSeq ?? _state.lastSeq,
          actualSeq: _state.lastSeq,
        );
      }
      await _compactLocked(
        rewrite: rewrite,
        retainOpsAfterSeq: retainOpsAfterSeq,
      );
      return stats;
    });
  });

  /// Performs a full structural and CRC32-C integrity verification across the
  /// Superblock, Base TOC, Base Index, every live chunk, and every WAL frame
  /// and operation payload.
  Future<WalPackVerification> verifyIntegrity() async {
    _ensureOpen();
    if (_shouldSyncExternalChanges) {
      try {
        await _rwLock.write(() {
          _ensureOpen();
          return _lockStrategy.withSharedLock(
            () => _syncLocked(forceReopen: true),
          );
        });
      } on Object catch (error) {
        return WalPackVerification(
          isValid: false,
          verifiedChunks: 0,
          verifiedWalFrames: 0,
          errors: List<String>.unmodifiable([
            'Sync before verification failed: $error',
          ]),
        );
      }
    }
    return _rwLock.read(() {
      _ensureOpen();
      return _lockStrategy.withSharedLock(
        () => verifyContainerIntegrity(
          backend: _backend,
          codecs: _codecs,
          limits: _options.limits,
          expectedAppId: _options.expectedAppId,
        ),
      );
    });
  }

  /// Flushes pending writes (if any) and closes the underlying backend and lock
  /// strategy.
  Future<void> close() => _rwLock.write(() async {
    if (_closed) {
      return;
    }
    _closed = true;
    _readCache?.clear();
    for (final MapEntry(key: watcher, value: stop)
        in _watchers.entries.toList()) {
      stop();
      unawaited(watcher.close());
    }
    _watchers.clear();
    try {
      if (!_options.readOnly && _hasUnflushedWrites) {
        var shouldFlush = true;
        if (_backend case final PathIdentityStorageBackend pathBackend) {
          try {
            final status = await pathBackend.checkPathIdentity();
            if (status == .missing || status == .inodeChanged) {
              shouldFlush = false;
            }
          } on Object {
            shouldFlush = false;
          }
        }
        if (shouldFlush) {
          try {
            await _backend.flush();
          } on WalPackNotFoundException {
            // File disappeared externally before final flush; still close.
          }
        }
        _hasUnflushedWrites = false;
      }
    } finally {
      try {
        await _backend.close();
      } finally {
        await _lockStrategy.close();
      }
    }
  });

  bool get _hasCrossProcessLocks => _lockStrategy is! NoLockStrategy;

  bool get _shouldSyncExternalChanges =>
      _hasCrossProcessLocks ||
      _backend is PathIdentityStorageBackend ||
      _pendingFullReload;

  bool get _needsReadRevalidation => _readsMustRevalidate || _pendingFullReload;

  Future<T> _withReadAccess<T>(Future<T> Function() action) =>
      _needsReadRevalidation ? _rwLock.write(action) : _rwLock.read(action);

  void _notifyWatchers(SyncResult result) {
    if (result is SyncUpToDate || _watchers.isEmpty) {
      return;
    }
    for (final controller in _watchers.keys.toList()) {
      if (!controller.isClosed && controller.hasListener) {
        controller.add(result);
      }
    }
  }

  LockSnapshotState _stateLockSnapshot() => (
    committed: _state.superblock.generation,
    pending: _state.superblock.generation,
    containerId: _state.superblock.containerId,
    snapshotId: _state.superblock.snapshotId,
  );

  bool _lockStateIndicatesChange(LockSnapshotState? lockState) {
    if (lockState == null) {
      return _hasCrossProcessLocks;
    }
    if (lockState.pending != lockState.committed) {
      return true;
    }
    final observed = _observedLockState;
    if (observed != null && lockState != observed) {
      return true;
    }
    if (observed != null &&
        lockState == observed &&
        (_backend is PathIdentityStorageBackend || lockState.committed == 0)) {
      // Already reconciled against this exact unchanged lock state; any
      // out-of-band file change will be caught by `checkPathIdentity()`, and
      // any peer lock update will break `lockState == observed`.
      return false;
    }
    final sb = _state.superblock;
    return lockState.committed != sb.generation ||
        lockState.containerId != sb.containerId ||
        lockState.snapshotId != sb.snapshotId;
  }

  /// Re-syncs before a read when a previous `ENOENT`/failed reload left
  /// [_pendingFullReload] set, or when the backend re-opens per operation and
  /// a peer may have replaced or modified it (must hold a lock).
  Future<void> _revalidateForReadLocked() async {
    if (_pendingFullReload) {
      await _syncLocked();
      return;
    }
    if (!_readsMustRevalidate) {
      return;
    }
    if (_backend case final PathIdentityStorageBackend pathBackend) {
      final pathStatus = await pathBackend.checkPathIdentity();
      if (pathStatus != .unchanged) {
        await _syncLocked();
        return;
      }
    }
    final lockState = _readLockSnapshotStateFor(_lockStrategy);
    if (lockState == null) {
      await _syncLocked();
      return;
    }
    if (lockState.pending != lockState.committed) {
      await _syncLocked(forceReopen: true);
      return;
    }
    if (_lockStateIndicatesChange(lockState)) {
      await _syncLocked();
    }
  }

  void _ensureOpen() {
    if (_closed) {
      throw const WalPackClosedException();
    }
    if (_poisonedError case final error?) {
      throw StateError(
        'WalPack handle is in an inconsistent state after a post-compaction '
        'reload failure ($error). Close and reopen the container.',
      );
    }
  }

  void _ensureWritable() {
    if (_options.readOnly) {
      throw const WalPackReadOnlyException();
    }
  }

  Future<SyncResult> _syncLocked({
    bool forceReopen = false,
    bool fromWatch = false,
  }) async {
    PathIdentityStorageBackend? pathBackend;
    PathIdentityStatus? pathStatus;
    if (_backend case final PathIdentityStorageBackend pb) {
      pathBackend = pb;
      pathStatus = await pb.checkPathIdentity();
      if (pathStatus == .missing) {
        _pendingFullReload = true;
        throw WalPackNotFoundException(_path ?? '<container>');
      }
    }

    final lockState = _hasCrossProcessLocks
        ? _readLockSnapshotStateFor(_lockStrategy)
        : null;
    final lockDiffers =
        _hasCrossProcessLocks && _lockStateIndicatesChange(lockState);

    var needReopen =
        forceReopen ||
        _pendingFullReload ||
        pathStatus == .inodeChanged ||
        lockDiffers;

    if (needReopen) {
      // Mark before reopen so any failure on a half-written external copy
      // guarantees a full superblock check on the next tick or read.
      _pendingFullReload = true;
      await _backend.reopen();
    } else if (pathStatus == .sameInodeModified) {
      // Mark before inspecting length/superblock so an in-place non-atomic
      // `cp` failure (even when `fileLength >= walEndOffset`) still forces
      // subsequent POSIX reads to revalidate.
      _pendingFullReload = true;
    }

    Future<void> completeSyncLockAndPathState({
      required bool clearUnsettledLock,
    }) async {
      _pendingFullReload = false;
      if (lockState != null && lockState.pending == lockState.committed) {
        _observedLockState = lockState;
      } else if (clearUnsettledLock) {
        _observedLockState = null;
      }
      if (pathStatus == .sameInodeModified && pathBackend != null) {
        await pathBackend.acknowledgePathIdentity();
      }
    }

    var needSuperblockCheck =
        needReopen || pathStatus == .sameInodeModified || _readsMustRevalidate;

    var fileLength = await _backend.length();
    if (fileLength < _state.walEndOffset) {
      needSuperblockCheck = true;
      if (!needReopen) {
        _pendingFullReload = true;
        needReopen = true;
        await _backend.reopen();
        fileLength = await _backend.length();
      }
    }

    if (fileLength < superblockSize) {
      await readAndDecodeSuperblock(_backend, fileLength, context: 'sync');
    }

    var superblockChanged = false;
    if (needSuperblockCheck) {
      final diskSb = await readAndDecodeSuperblock(
        _backend,
        fileLength,
        context: 'sync',
      );
      final memSb = _state.superblock;
      superblockChanged =
          diskSb.generation != memSb.generation ||
          diskSb.containerId != memSb.containerId ||
          diskSb.snapshotId != memSb.snapshotId ||
          diskSb.baseSeq != memSb.baseSeq ||
          diskSb.walStartOffset != memSb.walStartOffset ||
          diskSb.tocOffset != memSb.tocOffset ||
          diskSb.tocLength != memSb.tocLength ||
          diskSb.tocCrc32 != memSb.tocCrc32 ||
          diskSb.indexLength != memSb.indexLength ||
          diskSb.indexCrc32 != memSb.indexCrc32 ||
          diskSb.entryCount != memSb.entryCount ||
          diskSb.appId != memSb.appId;
    }

    final walShrank = fileLength < _state.walEndOffset;
    var walTailDiverged = false;
    if (!superblockChanged &&
        !walShrank &&
        (needReopen ||
            pathStatus == .sameInodeModified ||
            _readsMustRevalidate) &&
        _state.walFrames.isNotEmpty) {
      final lastFrame = _state.walFrames.last;
      final headerBytes = await _backend.readAt(
        lastFrame.fileOffset,
        frameHeaderSize,
      );
      final parsedHeader = tryParseFrameHeader(headerBytes);
      final trailerBytes = await _backend.readAt(
        _state.walEndOffset - frameTrailerSize,
        frameTrailerSize,
      );
      final trailerCrc = tryReadTrailerPayloadCrc(trailerBytes);
      if (parsedHeader == null ||
          parsedHeader.seq != lastFrame.seq ||
          frameHeaderSize + parsedHeader.payloadLen + frameTrailerSize !=
              lastFrame.frameLength ||
          trailerCrc == null ||
          (lastFrame.hasPayloadCrc32 && trailerCrc != lastFrame.payloadCrc32)) {
        walTailDiverged = true;
      }
    }

    if (superblockChanged || walShrank || walTailDiverged) {
      final oldSb = _state.superblock;
      final oldLastSeq = _state.lastSeq;
      final reloaded = await loadFullFromBackend(
        backend: _backend,
        expectedAppId: _options.expectedAppId,
        autoRecoverTornTail: _options.autoRecoverTornTail,
        readOnly: _options.readOnly,
        limits: _options.limits,
      );
      final upgradedFromLegacyZeroId =
          oldSb.containerId.isZero &&
          !reloaded.superblock.containerId.isZero &&
          lockState != null &&
          ((lockState.pending == lockState.committed &&
                  lockState.committed == reloaded.superblock.generation &&
                  lockState.containerId == reloaded.superblock.containerId &&
                  lockState.snapshotId == reloaded.superblock.snapshotId) ||
              (lockState.pending != lockState.committed &&
                  lockState.committed == oldSb.generation &&
                  lockState.pending == reloaded.superblock.generation &&
                  lockState.containerId.isZero));
      final sameContainer =
          !oldSb.containerId.isZero && !reloaded.superblock.containerId.isZero
          ? reloaded.superblock.containerId == oldSb.containerId
          : (oldSb.containerId.isZero &&
                    reloaded.superblock.containerId.isZero) ||
                upgradedFromLegacyZeroId;
      final wasReplaced =
          !sameContainer ||
          reloaded.superblock.generation <= oldSb.generation ||
          reloaded.lastSeq < oldLastSeq ||
          (!superblockChanged && walShrank) ||
          walTailDiverged;

      _state.replaceFromLoaded(reloaded);
      _hasUnflushedWrites = false;
      _needsTailTruncate = false;
      final reloadedScan = reloaded.scan;
      final unreadableTail =
          reloadedScan.hadTornTail || reloadedScan.corruption != null;
      _knownTornTailOffset = unreadableTail
          ? reloadedScan.validEndOffset
          : null;
      _knownTornTailFileLength = !unreadableTail
          ? null
          : reloadedScan.hadTornTail
          ? reloadedScan.validEndOffset + reloadedScan.tornBytes
          : fileLength;
      await completeSyncLockAndPathState(clearUnsettledLock: true);
      _readCache?.clear();
      final result = SyncCompacted(
        generation: _state.superblock.generation,
        seq: _state.lastSeq,
        wasReplaced: wasReplaced,
      );
      _notifyWatchers(result);
      return result;
    }

    if (fileLength == _state.walEndOffset) {
      await completeSyncLockAndPathState(clearUnsettledLock: false);
      _state.untruncatedTornBytes = 0;
      _state.untruncatedSealedTornSeq = null;
      _knownTornTailOffset = null;
      _knownTornTailFileLength = null;
      return SyncUpToDate(seq: _state.lastSeq);
    }

    if (fromWatch &&
        _knownTornTailOffset == _state.walEndOffset &&
        _knownTornTailFileLength == fileLength) {
      await completeSyncLockAndPathState(clearUnsettledLock: false);
      return SyncUpToDate(seq: _state.lastSeq);
    }

    final previousSeq = _state.lastSeq;
    final scan = await scanWalTail(
      backend: _backend,
      startOffset: _state.walEndOffset,
      fileLength: fileLength,
      expectedStartSeq: _state.lastSeq + 1,
      limits: _options.limits,
    );

    if (scan.corruption case final corruption?) {
      if (!_options.readOnly) {
        throw midWalCorruption(corruption);
      }
      _state.walCorruption = corruption;
    }
    if (scan.hadTornTail && !_options.autoRecoverTornTail) {
      throw WalPackCorruptException(
        'Corrupt WAL tail of ${scan.tornBytes} bytes at '
        'offset ${scan.validEndOffset}',
      );
    }

    await completeSyncLockAndPathState(clearUnsettledLock: false);
    _state.untruncatedTornBytes = scan.tornBytes;
    _state.untruncatedSealedTornSeq = scan.sealedTornSeq;
    if (scan.hadTornTail || scan.corruption != null) {
      _knownTornTailOffset = scan.validEndOffset;
      _knownTornTailFileLength = fileLength;
    } else {
      _knownTornTailOffset = null;
      _knownTornTailFileLength = null;
    }

    if (scan.frames.isEmpty) {
      return SyncUpToDate(seq: _state.lastSeq);
    }

    for (final frame in scan.frames) {
      _state.applyFrame(frame, onKeyInvalidated: _readCache?.remove);
      _state.walEndOffset += frame.frameLength;
    }

    final result = SyncAppended(
      fromSeq: previousSeq,
      toSeq: _state.lastSeq,
      frames: List<WalFrame>.unmodifiable(scan.frames),
    );
    _notifyWatchers(result);
    return result;
  }

  Future<void> _quarantinePendingSealedTailLocked() async {
    final sealedSeq = _state.untruncatedSealedTornSeq;
    if (sealedSeq == null || _state.untruncatedTornBytes <= 0) {
      return;
    }
    if (_backend case final QuarantineStorageBackend qBackend) {
      final path = await qBackend.quarantineTornTail(
        offset: _state.walEndOffset,
        length: _state.untruncatedTornBytes,
        seq: sealedSeq,
      );
      if (path != null) {
        _state.quarantinedTornBytes += _state.untruncatedTornBytes;
        _state.quarantinedTailPath = path;
      }
    }
    _state.untruncatedSealedTornSeq = null;
  }

  Future<void> _compactLocked({
    void Function(CompactBuilder builder)? rewrite,
    int? retainOpsAfterSeq,
  }) async {
    await _quarantinePendingSealedTailLocked();
    final currentSb = _state.superblock;
    final currentGen = currentSb.generation;
    final nextGen = currentGen + 1;
    final nextContainerId = currentSb.containerId.isZero
        ? WalPackId.random()
        : currentSb.containerId;
    var nextSnapshotId = WalPackId.random();
    while (nextSnapshotId == currentSb.snapshotId) {
      nextSnapshotId = WalPackId.random();
    }
    var beforeSwapReached = false;
    var swapped = false;

    try {
      final output = await compactContainer(
        backend: _backend,
        currentSuperblock: currentSb,
        liveChunks: _state.chunks,
        currentIndexes: _state.indexes,
        currentWalFrames: _state.walFrames,
        currentLastSeq: _state.lastSeq,
        options: _options,
        writerPool: _writerPool,
        rewrite: rewrite,
        retainOpsAfterSeq: retainOpsAfterSeq,
        nextContainerId: nextContainerId,
        nextSnapshotId: nextSnapshotId,
        onBeforeSwap: () {
          beforeSwapReached = true;
          if (_lockStrategy case final SnapshotIdentityLockStrategy snapLock) {
            snapLock.writeSnapshotStateSync(
              committed: currentGen,
              pending: nextGen,
              containerId: currentSb.containerId,
              snapshotId: WalPackId.zero,
            );
          }
        },
        onAfterSwap: () {
          swapped = true;
          if (_lockStrategy case final SnapshotIdentityLockStrategy snapLock) {
            snapLock.writeSnapshotStateSync(
              committed: nextGen,
              pending: nextGen,
              containerId: nextContainerId,
              snapshotId: nextSnapshotId,
            );
          }
        },
      );

      _state.replaceFromCompaction(output);
      _knownTornTailOffset = null;
      _knownTornTailFileLength = null;
      _pendingFullReload = false;
      _observedLockState = _stateLockSnapshot();
      _hasUnflushedWrites = false;
      _needsTailTruncate = false;
      _readCache?.clear();
      if (!swapped) {
        writeLockStateForSuperblock(_lockStrategy, output.superblock);
      }
    } on Object {
      if (swapped || beforeSwapReached) {
        try {
          await _backend.reopen();
          final reloaded = await loadFullFromBackend(
            backend: _backend,
            expectedAppId: _options.expectedAppId,
            autoRecoverTornTail: _options.autoRecoverTornTail,
            readOnly: _options.readOnly,
            limits: _options.limits,
          );
          _state.replaceFromLoaded(reloaded);
          _knownTornTailOffset = reloaded.scan.hadTornTail
              ? reloaded.scan.validEndOffset
              : null;
          _knownTornTailFileLength = reloaded.scan.hadTornTail
              ? reloaded.scan.validEndOffset + reloaded.scan.tornBytes
              : null;
          _pendingFullReload = false;
          _observedLockState = _stateLockSnapshot();
          _hasUnflushedWrites = false;
          _needsTailTruncate = false;
          _readCache?.clear();
          writeLockStateForSuperblock(_lockStrategy, reloaded.superblock);
        } on Object catch (reloadError) {
          _poisonedError = reloadError;
          _readCache?.clear();
        }
      }
      rethrow;
    }
  }
}

LockSnapshotState? _readLockSnapshotStateFor(LockStrategy lockStrategy) {
  if (lockStrategy case final SnapshotIdentityLockStrategy snapLock) {
    return snapLock.readSnapshotStateSync();
  }
  return null;
}

void _validateOptions(WalPackOptions options, CodecRegistry codecs) {
  RangeError.checkNotNegative(options.readCacheBytes, 'readCacheBytes');
  RangeError.checkNotNegative(options.minCompressBytes, 'minCompressBytes');
  if (options.lockTimeout case final timeout? when timeout.isNegative) {
    throw ArgumentError.value(timeout, 'lockTimeout', 'Must not be negative');
  }
  if (options.defaultCodecId != codecIdNone &&
      codecs[options.defaultCodecId] == null) {
    throw ArgumentError.value(
      options.defaultCodecId,
      'defaultCodecId',
      'Codec is not registered in WalPackOptions.codecs',
    );
  }

  final policy = options.compactionPolicy;
  if (policy.enabled) {
    RangeError.checkNotNegative(policy.minWalBytes, 'minWalBytes');
    if (policy.maxWalFrames < 1) {
      throw RangeError.value(
        policy.maxWalFrames,
        'maxWalFrames',
        'Must be >= 1',
      );
    }
    if (!policy.maxWalRatio.isFinite || policy.maxWalRatio <= 0) {
      throw RangeError.value(
        policy.maxWalRatio,
        'maxWalRatio',
        'Must be a finite positive number',
      );
    }
  }

  final limits = options.limits;
  for (final (value, name) in [
    (limits.maxTocBytes, 'maxTocBytes'),
    (limits.maxEntryCount, 'maxEntryCount'),
    (limits.maxFramePayloadBytes, 'maxFramePayloadBytes'),
    (limits.maxChunkRawBytes, 'maxChunkRawBytes'),
    (limits.maxKeyLength, 'maxKeyLength'),
    (limits.maxIndexHeaderBytes, 'maxIndexHeaderBytes'),
    (limits.maxBaseIndexBytes, 'maxBaseIndexBytes'),
  ]) {
    RangeError.checkNotNegative(value, name);
  }
  if (limits.maxFramePayloadBytes > maxEncodablePayloadLen) {
    throw RangeError.range(
      limits.maxFramePayloadBytes,
      1,
      maxEncodablePayloadLen,
      'maxFramePayloadBytes',
    );
  }
}

import 'dart:async';
import 'dart:typed_data';

import 'package:pro_binary/pro_binary.dart';

import '../backend/async_mutex.dart';
import '../backend/memory_backend.dart';
import '../backend/storage_backend.dart';
import '../codec/chunk_codec.dart';
import '../errors.dart';
import '../format/constants.dart';
import '../format/limits.dart';
import '../format/secondary_index.dart';
import '../format/superblock.dart';
import '../format/toc.dart';
import '../format/wal_frame.dart';
import '../integrity/crc32c.dart';
import '../io/io_stub.dart' if (dart.library.io) '../io/io_native.dart';
import 'commit_builder.dart';
import 'compactor.dart';
import 'index_store.dart';
import 'options.dart';
import 'results.dart';
import 'wal_scanner.dart';

const _readCoalesceMaxGap = 4096;
const int _readCoalesceMaxSpan = 256 * 1024;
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
    required Superblock superblock,
    required Map<String, ChunkMeta> chunks,
    required SortedKeyIndex sortedKeys,
    required SecondaryIndexStore indexes,
    required List<WalFrame> walFrames,
    required int walEndOffset,
    required int lastSeq,
    required int recoveredTornBytes,
    String? walCorruption,
  }) : _backend = backend,
       _lockStrategy = lockStrategy,
       _options = options,
       _codecs = codecs,
       _writerPool = writerPool,
       _readCache = options.readCacheBytes > 0
           ? _ChunkReadCache(options.readCacheBytes)
           : null,
       _superblock = superblock,
       _chunks = chunks,
       _sortedKeys = sortedKeys,
       _indexes = indexes,
       _walFrames = walFrames,
       _walEndOffset = walEndOffset,
       _lastSeq = lastSeq,
       _recoveredTornBytes = recoveredTornBytes,
       _walCorruption = walCorruption,
       _readsMustRevalidate =
           lockStrategy is! NoLockStrategy &&
           backend is TransientHandleStorageBackend &&
           backend.reopensOnEachAccess {
    _recountWalChunks();
  }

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
      return await open(
        backend: backend,
        options: _withResolvedLock(options, lockStrategy),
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
  }) async {
    final codecs = options.codecs ?? CodecRegistry.standard();
    _validateOptions(options, codecs);
    final lockStrategy = options.lockStrategy ?? const NoLockStrategy();
    final hasCrossProcessLocks = lockStrategy is! NoLockStrategy;
    final writerPool = options.writerPool ?? BinaryWriterPool.global;
    final resolvedOptions = _resolveOptions(
      options,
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
    final _LoadedContainer initialLoaded;

    if (hasCrossProcessLocks) {
      final sharedLoaded = await lockStrategy.withSharedLock(() async {
        await backend.reopen();
        final len = await backend.length();
        if (len == 0) {
          return null;
        }
        final res = await _loadFullFromBackend(
          backend: backend,
          expectedAppId: options.expectedAppId,
          autoRecoverTornTail: options.autoRecoverTornTail,
          readOnly: options.readOnly,
          limits: options.limits,
        );
        if (!options.readOnly &&
            lockStrategy is GenerationAwareLockStrategy &&
            lockStrategy.readGenerationSync() != res.superblock.generation) {
          lockGenNeedsSync = true;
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
          await backend.reopen();
          if (await backend.length() == 0) {
            await _initializeEmptyContainer(
              backend: backend,
              appId: options.appId,
              writerPool: writerPool,
              lockStrategy: lockStrategy,
            );
          }
          final res = await _loadFullFromBackend(
            backend: backend,
            expectedAppId: options.expectedAppId,
            autoRecoverTornTail: options.autoRecoverTornTail,
            readOnly: options.readOnly,
            limits: options.limits,
          );
          if (lockStrategy case final GenerationAwareLockStrategy genLock) {
            if (genLock.readGenerationSync() != res.superblock.generation) {
              genLock.writeGenerationSync(res.superblock.generation);
            }
            lockGenNeedsSync = false;
          }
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
            await _initializeEmptyContainer(
              backend: backend,
              appId: options.appId,
              writerPool: writerPool,
              lockStrategy: lockStrategy,
            );
          }
        });
      }
      initialLoaded = await lockStrategy.withSharedLock(
        () => _loadFullFromBackend(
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
    if (loaded.scan.hadTornTail) {
      recoveredTorn = loaded.scan.tornBytes;
      if (!options.readOnly) {
        loaded = await lockStrategy.withExclusiveLock(() async {
          if (hasCrossProcessLocks) {
            await backend.reopen();
          }
          final latestLen = await backend.length();
          final recheck = await _loadFullFromBackend(
            backend: backend,
            expectedAppId: options.expectedAppId,
            autoRecoverTornTail: options.autoRecoverTornTail,
            readOnly: options.readOnly,
            limits: options.limits,
          );
          recoveredTorn = recheck.scan.tornBytes;
          if (recheck.scan.hadTornTail &&
              recheck.scan.validEndOffset < latestLen) {
            await backend.truncate(recheck.scan.validEndOffset);
            await backend.flush();
            final reloaded = await _loadFullFromBackend(
              backend: backend,
              expectedAppId: options.expectedAppId,
              autoRecoverTornTail: options.autoRecoverTornTail,
              readOnly: options.readOnly,
              limits: options.limits,
            );
            if (lockStrategy case final GenerationAwareLockStrategy genLock) {
              genLock.writeGenerationSync(reloaded.superblock.generation);
              lockGenNeedsSync = false;
            }
            return reloaded;
          }
          if (lockStrategy case final GenerationAwareLockStrategy genLock) {
            if (genLock.readGenerationSync() != recheck.superblock.generation) {
              genLock.writeGenerationSync(recheck.superblock.generation);
            }
            lockGenNeedsSync = false;
          }
          return recheck;
        });
      }
    }

    if (lockGenNeedsSync &&
        !options.readOnly &&
        lockStrategy is GenerationAwareLockStrategy) {
      loaded = await lockStrategy.withExclusiveLock(() async {
        if (hasCrossProcessLocks) {
          await backend.reopen();
        }
        final sb = decodeSuperblock(await backend.readAt(0, superblockSize));
        if (lockStrategy.readGenerationSync() != sb.generation) {
          lockStrategy.writeGenerationSync(sb.generation);
        }
        if (sb.generation != loaded.superblock.generation) {
          final latestLen = await backend.length();
          final reloaded = await _loadFullFromBackend(
            backend: backend,
            expectedAppId: options.expectedAppId,
            autoRecoverTornTail: options.autoRecoverTornTail,
            readOnly: options.readOnly,
            limits: options.limits,
          );
          recoveredTorn = reloaded.scan.tornBytes;
          if (reloaded.scan.hadTornTail &&
              reloaded.scan.validEndOffset < latestLen) {
            await backend.truncate(reloaded.scan.validEndOffset);
            await backend.flush();
            return _loadFullFromBackend(
              backend: backend,
              expectedAppId: options.expectedAppId,
              autoRecoverTornTail: options.autoRecoverTornTail,
              readOnly: options.readOnly,
              limits: options.limits,
            );
          }
          return reloaded;
        }
        return loaded;
      });
    }

    return WalPack._(
      backend: backend,
      lockStrategy: lockStrategy,
      options: resolvedOptions,
      codecs: codecs,
      writerPool: writerPool,
      superblock: loaded.superblock,
      chunks: loaded.chunks,
      sortedKeys: loaded.sortedKeys,
      indexes: loaded.indexes,
      walFrames: loaded.walFrames,
      walEndOffset: loaded.scan.validEndOffset,
      lastSeq: loaded.lastSeq,
      recoveredTornBytes: recoveredTorn,
      walCorruption: loaded.scan.corruption,
    );
  }

  final StorageBackend _backend;
  final LockStrategy _lockStrategy;
  final WalPackOptions _options;
  final CodecRegistry _codecs;
  final BinaryWriterPool _writerPool;
  final _ChunkReadCache? _readCache;
  final _mutex = AsyncMutex();
  final bool _readsMustRevalidate;

  /// Active `watch()` streams mapped to their timer-cancel callbacks.
  final _watchers = <StreamController<SyncResult>, void Function()>{};

  /// Lock-file generation observed by the last read revalidation.
  int? _observedLockGeneration;

  Superblock _superblock;
  Map<String, ChunkMeta> _chunks;
  SortedKeyIndex _sortedKeys;
  SecondaryIndexStore _indexes;
  List<WalFrame> _walFrames;
  int _walEndOffset;
  int _lastSeq;
  int _recoveredTornBytes;
  String? _walCorruption;
  var _walChunkCount = 0;
  var _hasUnflushedWrites = false;
  var _closed = false;

  /// Underlying [StorageBackend] backing this container.
  StorageBackend get backend => _backend;

  /// Current compaction generation (`>= 1`).
  int get generation => _superblock.generation;

  /// Highest sequence number baked into the current Base Snapshot.
  int get baseSeq => _superblock.baseSeq;

  /// Latest committed transaction sequence number.
  int get lastSeq => _lastSeq;

  /// Optional 4-character ASCII application identifier (`null` if unset).
  String? get appId => _superblock.appId;

  /// Number of live chunks accessible across Base Snapshot and WAL tail.
  int get chunkCount {
    _ensureOpen();
    return _chunks.length;
  }

  /// Live (not copied) iterable of all chunk keys in unspecified order.
  ///
  /// Do not iterate it across an `await` that may commit or [sync]; copy it
  /// first (`chunkKeys.toList()`) or use [keysInRange] for sorted snapshots.
  Iterable<String> get chunkKeys {
    _ensureOpen();
    return _chunks.keys;
  }

  /// Iterable of all registered integer secondary index names.
  Iterable<String> get intIndexNames {
    _ensureOpen();
    return _indexes.intIndexNames;
  }

  /// Iterable of all registered string secondary index names.
  Iterable<String> get stringIndexNames {
    _ensureOpen();
    return _indexes.stringIndexNames;
  }

  /// Snapshot list of all live [ChunkMeta] entries.
  List<ChunkMeta> get chunks {
    _ensureOpen();
    return List<ChunkMeta>.unmodifiable(_chunks.values);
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
      return _sortedKeys.keysWithPrefix(prefix, limit: limit);
    }
    final pastPrefix = startAfter.compareTo(prefix) >= 0;
    return _sortedKeys.keysInRange(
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
    return _sortedKeys.keysInRange(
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
    return _indexes.queryInt(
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
    return _indexes.queryString(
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
  String? get walCorruption => _walCorruption;

  /// Returns `true` if `options.compactionPolicy` recommends compacting now.
  bool get shouldCompact {
    final policy = _options.compactionPolicy;
    return policy.enabled && policy.shouldCompact(stats);
  }

  /// Live storage and sequence statistics for this container.
  WalPackStats get stats {
    _ensureOpen();
    final walChunkCount = _walChunkCount;
    return WalPackStats(
      generation: _superblock.generation,
      baseSeq: _superblock.baseSeq,
      lastSeq: _lastSeq,
      totalBytes: _walEndOffset,
      snapshotBytes: _superblock.walStartOffset,
      walBytes: _walEndOffset - _superblock.walStartOffset,
      chunkCount: _chunks.length,
      walChunkCount: walChunkCount,
      walFrameCount: _walFrames.length,
      recoveredTornBytes: _recoveredTornBytes,
    );
  }

  /// Returns `true` if chunk [key] currently exists in the live index.
  bool containsChunk(String key) {
    _ensureOpen();
    return _chunks.containsKey(key);
  }

  /// Returns the [ChunkMeta] for [key], or `null` if absent.
  ChunkMeta? chunkMeta(String key) {
    _ensureOpen();
    return _chunks[key];
  }

  /// Reads and decompresses chunk [key], returning `null` if absent.
  ///
  /// The returned bytes are always a read-only view (copy them to mutate).
  /// When `options.readCacheBytes > 0`, cache hits are served without
  /// acquiring file locks or touching storage. Otherwise only the chunk range
  /// is read (`verifyChecksumOnRead` controls CRC32-C checks).
  Future<Uint8List?> readChunk(String key) => _mutex.synchronized(() {
    _ensureOpen();
    final meta = _chunks[key];
    if (meta == null) {
      return Future<Uint8List?>.value();
    }
    final cache = _readCache;
    if (cache != null) {
      final cached = cache.get(key);
      if (cached != null) {
        return Future<Uint8List?>.value(cached);
      }
    }
    return _lockStrategy.withSharedLock(() async {
      await _revalidateForReadLocked();
      final current = _chunks[key];
      if (current == null) {
        return null;
      }
      final raw = await _readAndDecodeChunk(current);
      return cache != null ? cache.put(key, raw) : raw.asUnmodifiableView();
    });
  });

  /// Batch-reads and decodes multiple chunks identified by [keys] under a
  /// single shared lock acquisition, sorting reads by file offset and
  /// coalescing nearby chunks into contiguous disk reads.
  ///
  /// Missing keys are omitted from the returned map. Duplicate keys are
  /// deduplicated automatically.
  Future<Map<String, Uint8List>> readChunks(Iterable<String> keys) =>
      _mutex.synchronized(() => _readChunksLocked(keys));

  /// Finds keys starting with [prefix] via binary search and batch-reads their
  /// decoded payloads in a single coalesced pass.
  ///
  /// Pass the last key of the previous page as [startAfter] to paginate with
  /// bounded memory.
  Future<Map<String, Uint8List>> readPrefix(
    String prefix, {
    int? limit,
    String? startAfter,
  }) => _mutex.synchronized(() {
    _ensureOpen();
    final keys = _prefixKeys(
      prefix,
      limit: limit,
      startAfter: startAfter,
    );
    if (keys.isEmpty) {
      return Future<Map<String, Uint8List>>.value({});
    }
    return _readChunksLocked(keys);
  });

  /// Finds keys within `[start, end)` via binary search and batch-reads their
  /// decoded payloads in a single coalesced pass.
  Future<Map<String, Uint8List>> readRange({
    String? start,
    String? end,
    bool includeStart = true,
    bool includeEnd = false,
    int? limit,
  }) => _mutex.synchronized(() {
    _ensureOpen();
    final keys = _sortedKeys.keysInRange(
      start: start,
      end: end,
      includeStart: includeStart,
      includeEnd: includeEnd,
      limit: limit,
    );
    if (keys.isEmpty) {
      return Future<Map<String, Uint8List>>.value({});
    }
    return _readChunksLocked(keys);
  });

  /// Queries secondary integer index [indexName] via binary search and
  /// batch-reads matching chunks in a single coalesced pass.
  Future<Map<String, Uint8List>> readIntIndex(
    String indexName, {
    int? min,
    int? max,
    bool includeMin = true,
    bool includeMax = true,
    int? limit,
  }) => _mutex.synchronized(() {
    _ensureOpen();
    final keys = _indexes.queryInt(
      indexName,
      min: min,
      max: max,
      includeMin: includeMin,
      includeMax: includeMax,
      limit: limit,
    );
    if (keys.isEmpty) {
      return Future<Map<String, Uint8List>>.value({});
    }
    return _readChunksLocked(keys);
  });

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
  }) => _mutex.synchronized(() {
    _ensureOpen();
    final keys = _indexes.queryString(
      indexName,
      prefix: prefix,
      min: min,
      max: max,
      includeMin: includeMin,
      includeMax: includeMax,
      limit: limit,
    );
    if (keys.isEmpty) {
      return Future<Map<String, Uint8List>>.value({});
    }
    return _readChunksLocked(keys);
  });

  Future<Map<String, Uint8List>> _readChunksLocked(
    Iterable<String> keys,
  ) async {
    _ensureOpen();
    final result = <String, Uint8List>{};
    final orderedKeys = <String>[];
    final misses = <ChunkMeta>[];
    final seen = <String>{};
    final cache = _readCache;

    for (final key in keys) {
      if (!seen.add(key)) {
        continue;
      }
      final meta = _chunks[key];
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

    if (misses.isEmpty) {
      return result;
    }

    await _lockStrategy.withSharedLock(() async {
      if (_readsMustRevalidate) {
        final generation = _superblock.generation;
        final seq = _lastSeq;
        await _revalidateForReadLocked();
        if (generation != _superblock.generation || seq != _lastSeq) {
          // Offsets resolved before the sync may point into a replaced file.
          final current = <ChunkMeta>[];
          for (final stale in misses) {
            final meta = _chunks[stale.key];
            if (meta != null) {
              current.add(meta);
            } else {
              orderedKeys.remove(stale.key);
            }
          }
          misses
            ..clear()
            ..addAll(current);
        }
      }
      misses.sort((a, b) => a.offset.compareTo(b.offset));
      var idx = 0;
      while (idx < misses.length) {
        final first = misses[idx];
        if (first.storedLength == 0 ||
            first.storedLength >= _readCoalesceMaxSpan) {
          final raw = await _readAndDecodeChunk(first);
          result[first.key] = cache != null
              ? cache.put(first.key, raw)
              : raw.asUnmodifiableView();
          idx++;
          continue;
        }

        final spanStart = first.offset;
        var spanEnd = spanStart + first.storedLength;
        var endIdx = idx + 1;
        while (endIdx < misses.length) {
          final next = misses[endIdx];
          final nextEnd = next.offset + next.storedLength;
          if (next.offset - spanEnd <= _readCoalesceMaxGap &&
              nextEnd - spanStart <= _readCoalesceMaxSpan) {
            if (nextEnd > spanEnd) {
              spanEnd = nextEnd;
            }
            endIdx++;
          } else {
            break;
          }
        }

        if (endIdx == idx + 1) {
          final raw = await _readAndDecodeChunk(first);
          result[first.key] = cache != null
              ? cache.put(first.key, raw)
              : raw.asUnmodifiableView();
        } else {
          final spanBytes = await _backend.readAt(
            spanStart,
            spanEnd - spanStart,
          );
          for (var k = idx; k < endIdx; k++) {
            final meta = misses[k];
            final rel = meta.offset - spanStart;
            final storedView = Uint8List.sublistView(
              spanBytes,
              rel,
              rel + meta.storedLength,
            );
            final raw = _decodeStoredChunk(
              meta,
              storedView,
              copyIfUncompressed: true,
            );
            result[meta.key] = cache != null
                ? cache.put(meta.key, raw)
                : raw.asUnmodifiableView();
          }
        }
        idx = endIdx;
      }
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
  ) => _mutex.synchronized(() {
    _ensureOpen();
    final meta = _chunks[key];
    if (meta == null) {
      return Future<T?>.value();
    }
    final cache = _readCache;
    if (cache != null) {
      final cached = cache.get(key);
      if (cached != null) {
        return Future<T?>.value(decode(BinaryReader(cached)));
      }
    }
    return _lockStrategy.withSharedLock(() async {
      await _revalidateForReadLocked();
      final current = _chunks[key];
      if (current == null) {
        return null;
      }
      final raw = await _readAndDecodeChunk(current);
      final bytes = cache != null ? cache.put(key, raw) : raw;
      return decode(BinaryReader(bytes));
    });
  });

  /// Reads the raw stored (possibly compressed) bytes of chunk [key] along with
  /// its [ChunkMeta] without decompressing, or `null` if absent.
  Future<({ChunkMeta meta, Uint8List storedBytes})?> readChunkRaw(String key) =>
      _mutex.synchronized(() {
        _ensureOpen();
        final meta = _chunks[key];
        if (meta == null) {
          return Future<({ChunkMeta meta, Uint8List storedBytes})?>.value();
        }
        return _lockStrategy.withSharedLock(() async {
          await _revalidateForReadLocked();
          final meta = _chunks[key];
          if (meta == null) {
            return null;
          }
          final stored = meta.storedLength == 0
              ? Uint8List(0)
              : await _backend.readAt(meta.offset, meta.storedLength);
          if (_options.verifyChecksumOnRead) {
            final computed = crc32c(stored);
            if (computed != meta.payloadCrc32) {
              throw WalPackCorruptException(
                'Chunk "$key" CRC32-C mismatch: '
                'stored=0x${meta.payloadCrc32.toRadixString(16)}, '
                'computed=0x${computed.toRadixString(16)}',
              );
            }
          }
          return (meta: meta, storedBytes: stored.asUnmodifiableView());
        });
      });

  /// Returns WAL frame index metadata filtered by optional `(afterSeq, toSeq]`.
  Future<List<WalFrame>> readWalFrames({int? afterSeq, int? toSeq}) =>
      _mutex.synchronized(() {
        _ensureOpen();
        final result = <WalFrame>[];
        for (final frame in _walFrames) {
          if (afterSeq != null && frame.seq <= afterSeq) {
            continue;
          }
          if (toSeq != null && frame.seq > toSeq) {
            break;
          }
          result.add(frame);
        }
        return Future<List<WalFrame>>.value(
          List<WalFrame>.unmodifiable(result),
        );
      });

  /// Reads and decodes all WAL operations whose sequence numbers fall within
  /// `(afterSeq, toSeq]`.
  Future<List<WalOp>> readOps({int? afterSeq, int? toSeq}) =>
      _mutex.synchronized(() {
        _ensureOpen();
        return _lockStrategy.withSharedLock(() async {
          await _revalidateForReadLocked();
          final result = <WalOp>[];
          for (final frame in _walFrames) {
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
  /// encoded frame would exceed `limits.maxFramePayloadBytes` or
  /// `limits.maxIndexHeaderBytes`.
  ///
  /// Payload buffers passed to the builder are written zero-copy: do not
  /// modify them until the returned future completes.
  ///
  /// If `options.compactionPolicy` triggers after this commit, compaction runs
  /// automatically before returning. A failure of that compaction does not
  /// fail the (already durable) commit; it is reported via
  /// [CommitCommitted.autoCompactionError].
  Future<CommitResult> commit(
    void Function(CommitBuilder tx) build, {
    int? expectedSeq,
    bool? flush,
  }) => _executeCommit(
    expectedSeq: expectedSeq,
    flush: flush,
    buildFrame: (nextSeq, offset) {
      final tx = CommitBuilder(
        codecs: _codecs,
        defaultCodecId: _options.defaultCodecId,
        minCompressBytes: _options.minCompressBytes,
        writerPool: _writerPool,
        existingKeyLookup: _chunks.containsKey,
        existingMetaLookup: (key) => _chunks[key],
        existingIndexLookup: _indexes.indexForChunk,
        liveKeysInRange:
            ({start, end, includeStart = true, includeEnd = false}) =>
                _sortedKeys.keysInRange(
                  start: start,
                  end: end,
                  includeStart: includeStart,
                  includeEnd: includeEnd,
                ),
        limits: _options.limits,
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
  }) => _mutex.synchronized(() {
    _ensureOpen();
    _ensureWritable();

    return _lockStrategy.withExclusiveLock<CommitResult>(() async {
      final previousSeq = _lastSeq;
      if (_hasCrossProcessLocks) {
        final syncOutcome = await _syncLocked();
        if (expectedSeq != null) {
          switch (syncOutcome) {
            case SyncCompacted():
              // A peer compaction may have rewritten or deleted chunks via
              // `compact(rewrite:)` without advancing `lastSeq`, so the
              // caller's snapshot can no longer be trusted.
              return CommitConflict(
                expectedSeq: expectedSeq,
                actualSeq: _lastSeq,
                missingFrames: const [],
                wasCompacted: true,
              );
            case SyncAppended(:final frames):
              if (_lastSeq != expectedSeq) {
                final missing = expectedSeq >= previousSeq
                    ? frames
                    : _walFrames.where((f) => f.seq > expectedSeq).toList();
                return CommitConflict(
                  expectedSeq: expectedSeq,
                  actualSeq: _lastSeq,
                  missingFrames: List<WalFrame>.unmodifiable(missing),
                  wasCompacted: false,
                );
              }
            case SyncUpToDate():
              break;
          }
        }
      }

      if (expectedSeq != null && expectedSeq != _lastSeq) {
        final missing = expectedSeq >= _superblock.baseSeq
            ? _walFrames.where((f) => f.seq > expectedSeq).toList()
            : const <WalFrame>[];
        return CommitConflict(
          expectedSeq: expectedSeq,
          actualSeq: _lastSeq,
          missingFrames: List<WalFrame>.unmodifiable(missing),
          wasCompacted: expectedSeq < _superblock.baseSeq,
        );
      }

      final nextSeq = _lastSeq + 1;
      final encoded = buildFrame(nextSeq, _walEndOffset);
      if (encoded == null) {
        return CommitNoOp(seq: _lastSeq);
      }

      try {
        await _backend.writeSegmentsAt(_walEndOffset, encoded.segments);
        if (flush ?? _options.flushOnCommit) {
          await _backend.flush();
          _hasUnflushedWrites = false;
        } else {
          _hasUnflushedWrites = true;
        }
      } on Object {
        // Roll back partial tail writes (e.g. ENOSPC) so the same live
        // process never writes a shorter subsequent frame ahead of torn data.
        try {
          await _backend.truncate(_walEndOffset);
        } on Object {
          // Best-effort cleanup; disk recovery still heals torn tails.
        }
        rethrow;
      }

      _applyFrameInMemory(encoded.frame);
      _walEndOffset += encoded.totalBytes;

      if (shouldCompact) {
        try {
          await _compactLocked();
        } on Object catch (error) {
          // The frame is already durable and applied: report success so the
          // caller never re-applies a non-idempotent transaction.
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
  /// [data] is read when the commit executes (after any queued operations)
  /// and written zero-copy: do not modify it until the returned future
  /// completes. With [skipIfUnchanged], returns [CommitNoOp] without writing
  /// when the stored chunk is already identical (see
  /// [CommitBuilder.putChunk]).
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
  }) => commit(
    (tx) => tx.putChunk(
      key,
      data,
      codecId: codecId,
      kind: kind,
      flags: flags,
      intIndexes: intIndexes,
      stringIndexes: stringIndexes,
      skipIfUnchanged: skipIfUnchanged,
    ),
    expectedSeq: expectedSeq,
    flush: flush,
  );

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
  }) => commit(
    (tx) => tx.putChunkWith(
      key,
      encode,
      codecId: codecId,
      kind: kind,
      flags: flags,
      initialBufferSize: initialBufferSize,
      intIndexes: intIndexes,
      stringIndexes: stringIndexes,
      skipIfUnchanged: skipIfUnchanged,
    ),
    expectedSeq: expectedSeq,
    flush: flush,
  );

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
  /// [payload] is written zero-copy: do not modify it until the returned
  /// future completes.
  Future<CommitResult> appendOp({
    required int opType,
    required Uint8List payload,
    int flags = 0,
    int codecId = codecIdNone,
    int? expectedSeq,
    bool? flush,
  }) {
    RangeError.checkValueInInterval(opType, 0, 65535, 'opType');
    RangeError.checkValueInInterval(flags, 0, 255, 'flags');
    if (payload.length > _options.limits.maxChunkRawBytes) {
      throw ArgumentError.value(
        payload.length,
        'payload',
        'Op payload (${payload.length}) exceeds maxChunkRawBytes '
            '(${_options.limits.maxChunkRawBytes})',
      );
    }
    return _executeCommit(
      expectedSeq: expectedSeq,
      flush: flush,
      buildFrame: (nextSeq, offset) {
        var actualCodec = codecIdNone;
        var storedBytes = payload;
        if (codecId != codecIdNone &&
            payload.length >= _options.minCompressBytes) {
          final encoded = _codecs.require(codecId).encode(payload);
          if (encoded.length < payload.length) {
            actualCodec = codecId;
            storedBytes = encoded;
          }
        }
        return buildSingleOpFrameBytes(
          seq: nextSeq,
          fileOffset: offset,
          opType: opType,
          flags: flags,
          codecId: actualCodec,
          rawLength: payload.length,
          storedBytes: storedBytes,
          writerPool: _writerPool,
          limits: _options.limits,
        );
      },
    );
  }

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
  }) {
    _ensureOpen();
    _ensureWritable();
    RangeError.checkValueInInterval(opType, 0, 65535, 'opType');
    RangeError.checkValueInInterval(flags, 0, 255, 'flags');
    final writer = _writerPool.acquireInstance(initialBufferSize);
    final Uint8List raw;
    try {
      encode(writer);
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
  }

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
  ///
  /// ```dart
  /// await pack.commitWithRetry(
  ///   () => pack.readChunk('counter'),
  ///   (tx, current) => tx.putChunk(
  ///     'counter',
  ///     Uint8List.fromList([(current?.first ?? 0) + 1]),
  ///   ),
  /// );
  /// ```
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
      if (_hasCrossProcessLocks) {
        await sync();
      }
      final seq = _lastSeq;
      final value = await read();
      final result = await commit(
        (tx) => write(tx, value),
        expectedSeq: seq,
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
  Future<void> copyTo(StorageBackend destination) => _mutex.synchronized(() {
    _ensureOpen();
    if (identical(destination, _backend)) {
      throw ArgumentError.value(
        destination,
        'destination',
        'Cannot copy a container onto its own backend',
      );
    }
    return _lockStrategy.withSharedLock(() async {
      if (_hasCrossProcessLocks) {
        await _syncLocked();
      }
      await destination.truncate(0);
      var pos = 0;
      while (pos < _walEndOffset) {
        final remaining = _walEndOffset - pos;
        final take = remaining > _copyBufferBytes
            ? _copyBufferBytes
            : remaining;
        final bytes = await _backend.readAt(pos, take);
        await destination.writeSegmentsAt(pos, [bytes]);
        pos += take;
      }
      await destination.flush();
    });
  });

  /// Returns a consistent copy of the committed container as bytes, ready for
  /// `WalPack.inMemory(initialBytes: ...)`, downloads, or Web persistence
  /// (IndexedDB / OPFS).
  Future<Uint8List> exportBytes() async {
    final memory = MemoryStorageBackend(
      initialCapacity: _walEndOffset < 64 ? 64 : _walEndOffset,
    );
    await copyTo(memory);
    return memory.toBytes();
  }

  /// Polls for changes committed by other processes or handles and emits
  /// every [SyncAppended] / [SyncCompacted] (never [SyncUpToDate]).
  ///
  /// Each tick is a cheap [sync] (a lock-file generation check plus one
  /// length query when nothing changed). Ticks never overlap, the stream
  /// pauses polling while paused, and it closes when this handle is closed.
  /// Sync failures are delivered as stream errors.
  ///
  /// ```dart
  /// final sub = pack.watch().listen((change) => reloadUi(change));
  /// ```
  Stream<SyncResult> watch({
    Duration interval = const Duration(milliseconds: 250),
  }) {
    if (interval <= Duration.zero) {
      throw ArgumentError.value(interval, 'interval', 'Must be positive');
    }
    _ensureOpen();
    Timer? timer;
    var busy = false;
    late final StreamController<SyncResult> controller;

    Future<void> tick() async {
      if (controller.isClosed) {
        timer?.cancel();
        return;
      }
      if (busy) {
        return;
      }
      busy = true;
      try {
        final result = await sync();
        if (result is! SyncUpToDate && !controller.isClosed) {
          controller.add(result);
        }
      } on WalPackClosedException {
        timer?.cancel();
        await controller.close();
      } on Object catch (error, stack) {
        if (!controller.isClosed) {
          controller.addError(error, stack);
        }
      } finally {
        busy = false;
      }
    }

    void start() => timer = Timer.periodic(interval, (_) => tick());
    void stop() => timer?.cancel();

    controller = StreamController<SyncResult>(
      onListen: start,
      onPause: stop,
      onResume: start,
      onCancel: () {
        stop();
        _watchers.remove(controller);
      },
    );
    _watchers[controller] = stop;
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
      _mutex.synchronized(() {
        _ensureOpen();
        return _lockStrategy.withSharedLock(
          () => _syncLocked(forceReopen: forceReopen),
        );
      });

  /// Rebuilds the container using Copy-on-Write (`atomicReplace`), reclaiming
  /// space from overwritten/deleted chunks and compacted WAL frames while
  /// advancing [generation].
  ///
  /// Optionally transforms snapshot chunks via [rewrite] or retains WAL
  /// operations newer than [retainOpsAfterSeq] in the compacted WAL tail.
  Future<WalPackStats> compact({
    void Function(CompactBuilder builder)? rewrite,
    int? retainOpsAfterSeq,
  }) => _mutex.synchronized(() {
    _ensureOpen();
    _ensureWritable();
    return _lockStrategy.withExclusiveLock(() async {
      if (_hasCrossProcessLocks) {
        await _syncLocked(forceReopen: true);
      }
      await _compactLocked(
        rewrite: rewrite,
        retainOpsAfterSeq: retainOpsAfterSeq,
      );
      return stats;
    });
  });

  /// Performs a full structural and CRC32-C integrity verification across the
  /// Superblock, Base TOC, every live chunk, and every WAL frame payload.
  Future<WalPackVerification> verifyIntegrity() => _mutex.synchronized(() {
    _ensureOpen();
    return _lockStrategy.withSharedLock(() async {
      final errors = <String>[];
      if (_hasCrossProcessLocks) {
        try {
          await _syncLocked(forceReopen: true);
        } on Object catch (error) {
          errors.add('Sync before verification failed: $error');
          return WalPackVerification(
            isValid: false,
            verifiedChunks: 0,
            verifiedWalFrames: 0,
            errors: List<String>.unmodifiable(errors),
          );
        }
      }
      var verifiedChunks = 0;
      var verifiedWalFrames = 0;

      final fileLength = await _backend.length();
      if (fileLength < superblockSize) {
        errors.add(
          'File shorter than superblock: $fileLength < $superblockSize',
        );
        return WalPackVerification(
          isValid: false,
          verifiedChunks: 0,
          verifiedWalFrames: 0,
          errors: List<String>.unmodifiable(errors),
        );
      }

      final Superblock sb;
      try {
        final sbBytes = await _backend.readAt(0, superblockSize);
        sb = decodeSuperblock(sbBytes);
        if (_options.expectedAppId != null &&
            sb.appId != _options.expectedAppId) {
          errors.add(
            'App ID mismatch: expected "${_options.expectedAppId}", '
            'found "${sb.appId}"',
          );
        }
      } on Object catch (error) {
        errors.add('Superblock check failed: $error');
        return WalPackVerification(
          isValid: false,
          verifiedChunks: 0,
          verifiedWalFrames: 0,
          errors: List<String>.unmodifiable(errors),
        );
      }

      if (sb.walStartOffset > fileLength) {
        errors.add(
          'Superblock walStartOffset (${sb.walStartOffset}) exceeds file '
          'length ($fileLength)',
        );
      } else {
        if (sb.tocLength > _options.limits.maxTocBytes) {
          errors.add(
            'Base TOC length (${sb.tocLength}) exceeds maxTocBytes '
            '(${_options.limits.maxTocBytes})',
          );
        } else if (sb.entryCount > _options.limits.maxEntryCount) {
          errors.add(
            'Base TOC entryCount (${sb.entryCount}) exceeds maxEntryCount '
            '(${_options.limits.maxEntryCount})',
          );
        } else if (sb.indexLength > _options.limits.maxBaseIndexBytes) {
          errors.add(
            'Base Index length (${sb.indexLength}) exceeds maxBaseIndexBytes '
            '(${_options.limits.maxBaseIndexBytes})',
          );
        } else if (sb.entryCount == 0 &&
            (sb.tocLength != 0 || sb.hasBaseIndex)) {
          errors.add('Non-zero tocLength or Base Index for empty entryCount');
        } else if (sb.entryCount > 0 && sb.tocLength == 0) {
          errors.add(
            'Zero tocLength for non-empty entryCount (${sb.entryCount})',
          );
        } else if (sb.entryCount > 0) {
          try {
            final headerLen = sb.walStartOffset - sb.tocOffset;
            final sectionBytes = await _backend.readAt(sb.tocOffset, headerLen);
            final tocBytes = sb.hasBaseIndex
                ? Uint8List.sublistView(sectionBytes, 0, sb.tocLength)
                : sectionBytes;
            List<ChunkMeta>? tocEntries;
            if (crc32c(tocBytes) != sb.tocCrc32) {
              errors.add('Base TOC CRC32-C mismatch');
            } else {
              tocEntries = decodeToc(
                tocBytes,
                sb.entryCount,
                limits: _options.limits,
                expectedTocOffset: sb.tocOffset,
              );
            }
            if (sb.hasBaseIndex) {
              final idxBytes = Uint8List.sublistView(
                sectionBytes,
                sb.tocLength,
              );
              if (crc32c(idxBytes) != sb.indexCrc32) {
                errors.add('Base Index CRC32-C mismatch');
              } else if (tocEntries != null) {
                decodeBaseIndex(
                  idxBytes,
                  tocEntries: tocEntries,
                  limits: _options.limits,
                );
              }
            }
          } on Object catch (error) {
            errors.add('Base TOC/Index verification failed: $error');
          }
        }

        final scan = await scanWalTail(
          backend: _backend,
          startOffset: sb.walStartOffset,
          fileLength: fileLength,
          expectedStartSeq: sb.baseSeq + 1,
          verifyAllPayloads: true,
          limits: _options.limits,
        );
        verifiedWalFrames = scan.frames.length;
        if (scan.corruption case final corruption?) {
          errors.add(corruption);
        }
        if (scan.hadTornTail) {
          errors.add(
            'Unrecovered or corrupt WAL tail of ${scan.tornBytes} bytes '
            'at offset ${scan.validEndOffset}',
          );
        }
      }

      for (final meta in _chunks.values) {
        try {
          if (meta.offset + meta.storedLength > fileLength) {
            errors.add(
              'Chunk "${meta.key}" range [${meta.offset}, '
              '${meta.offset + meta.storedLength}) exceeds file length '
              '$fileLength',
            );
            continue;
          }
          final raw = await _readAndDecodeChunk(
            meta,
            forceVerifyChecksum: true,
          );
          if (raw.length != meta.rawLength) {
            errors.add(
              'Chunk "${meta.key}" decoded length ${raw.length} != '
              '${meta.rawLength}',
            );
            continue;
          }
          verifiedChunks++;
        } on Object catch (error) {
          errors.add('Chunk "${meta.key}" verification failed: $error');
        }
      }

      return WalPackVerification(
        isValid: errors.isEmpty,
        verifiedChunks: verifiedChunks,
        verifiedWalFrames: verifiedWalFrames,
        errors: List<String>.unmodifiable(errors),
      );
    });
  });

  /// Flushes pending writes (if any) and closes the underlying backend and lock
  /// strategy.
  Future<void> close() => _mutex.synchronized(() async {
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
        await _backend.flush();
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

  /// Re-syncs before a read when the backend re-opens the file per operation
  /// and a peer may have replaced it via `compact()` (must hold a lock).
  Future<void> _revalidateForReadLocked() async {
    if (!_readsMustRevalidate) {
      return;
    }
    if (_lockStrategy case final GenerationAwareLockStrategy genLock) {
      // React to a generation *change*: a lock file that lags the superblock
      // (e.g. copied without its lock, or read-only peers only) must not
      // force a full sync on every read.
      final lockGen = genLock.readGenerationSync();
      if (lockGen == _superblock.generation ||
          lockGen == _observedLockGeneration) {
        return;
      }
      await _syncLocked();
      _observedLockGeneration = lockGen;
      return;
    }
    await _syncLocked();
  }

  void _ensureOpen() {
    if (_closed) {
      throw const WalPackClosedException();
    }
  }

  void _ensureWritable() {
    if (_options.readOnly) {
      throw const WalPackReadOnlyException();
    }
  }

  Future<Uint8List> _readAndDecodeChunk(
    ChunkMeta meta, {
    bool forceVerifyChecksum = false,
  }) async {
    if (meta.rawLength > _options.limits.maxChunkRawBytes) {
      throw WalPackCorruptException(
        'Chunk "${meta.key}" rawLength (${meta.rawLength}) exceeds '
        'maxChunkRawBytes (${_options.limits.maxChunkRawBytes})',
      );
    }
    final stored = meta.storedLength == 0
        ? Uint8List(0)
        : await _backend.readAt(meta.offset, meta.storedLength);

    return _decodeStoredChunk(
      meta,
      stored,
      forceVerifyChecksum: forceVerifyChecksum,
    );
  }

  Uint8List _decodeStoredChunk(
    ChunkMeta meta,
    Uint8List stored, {
    bool forceVerifyChecksum = false,
    bool copyIfUncompressed = false,
  }) {
    if (meta.rawLength > _options.limits.maxChunkRawBytes) {
      throw WalPackCorruptException(
        'Chunk "${meta.key}" rawLength (${meta.rawLength}) exceeds '
        'maxChunkRawBytes (${_options.limits.maxChunkRawBytes})',
      );
    }
    if (forceVerifyChecksum || _options.verifyChecksumOnRead) {
      final computed = crc32c(stored);
      if (computed != meta.payloadCrc32) {
        throw WalPackCorruptException(
          'Chunk "${meta.key}" CRC32-C mismatch: '
          'stored=0x${meta.payloadCrc32.toRadixString(16)}, '
          'computed=0x${computed.toRadixString(16)}',
        );
      }
    }
    if (copyIfUncompressed && meta.codecId == codecIdNone) {
      if (stored.length != meta.rawLength) {
        throw WalPackCodecException(
          'Raw length mismatch for uncompressed chunk: '
          'got ${stored.length}, expected ${meta.rawLength}',
        );
      }
      return Uint8List.fromList(stored);
    }
    return _codecs.require(meta.codecId).decode(stored, meta.rawLength);
  }

  Future<SyncResult> _syncLocked({bool forceReopen = false}) async {
    var needSuperblockCheck = forceReopen;

    if (!forceReopen && _hasCrossProcessLocks) {
      if (_lockStrategy case final GenerationAwareLockStrategy genLock) {
        final lockGen = genLock.readGenerationSync();
        if (lockGen != _superblock.generation) {
          needSuperblockCheck = true;
          await _backend.reopen();
        }
      } else {
        needSuperblockCheck = true;
        await _backend.reopen();
      }
    } else if (forceReopen && _hasCrossProcessLocks) {
      await _backend.reopen();
    }

    var fileLength = await _backend.length();
    if (fileLength < superblockSize) {
      throw WalPackCorruptException(
        'Container shorter than superblock during sync ($fileLength bytes)',
      );
    }

    if (fileLength < _walEndOffset && !needSuperblockCheck) {
      // File unexpectedly shrank without a generation change seen in lock file:
      // reopen and inspect the disk superblock before assuming corruption.
      needSuperblockCheck = true;
      if (_hasCrossProcessLocks) {
        await _backend.reopen();
        fileLength = await _backend.length();
        if (fileLength < superblockSize) {
          throw WalPackCorruptException(
            'Container shorter than superblock during sync ($fileLength bytes)',
          );
        }
      }
    }

    if (needSuperblockCheck) {
      final sbBytes = await _backend.readAt(0, superblockSize);
      final diskSb = decodeSuperblock(sbBytes);
      if (diskSb.generation != _superblock.generation) {
        final reloaded = await _loadFullFromBackend(
          backend: _backend,
          expectedAppId: _options.expectedAppId,
          autoRecoverTornTail: _options.autoRecoverTornTail,
          readOnly: _options.readOnly,
          limits: _options.limits,
        );
        _superblock = reloaded.superblock;
        _chunks = reloaded.chunks;
        _sortedKeys = reloaded.sortedKeys;
        _indexes = reloaded.indexes;
        _walFrames = reloaded.walFrames;
        _walEndOffset = reloaded.scan.validEndOffset;
        _lastSeq = reloaded.lastSeq;
        _recoveredTornBytes += reloaded.scan.tornBytes;
        _walCorruption = reloaded.scan.corruption;
        _recountWalChunks();
        _readCache?.clear();
        return SyncCompacted(
          generation: _superblock.generation,
          seq: _lastSeq,
        );
      }
    }

    if (fileLength < _walEndOffset) {
      throw WalPackCorruptException(
        'Container shrank unexpectedly from $_walEndOffset to $fileLength '
        'bytes',
      );
    }
    if (fileLength == _walEndOffset) {
      return SyncUpToDate(seq: _lastSeq);
    }

    final previousSeq = _lastSeq;
    final scan = await scanWalTail(
      backend: _backend,
      startOffset: _walEndOffset,
      fileLength: fileLength,
      expectedStartSeq: _lastSeq + 1,
      limits: _options.limits,
    );

    if (scan.corruption case final corruption?) {
      if (!_options.readOnly) {
        throw _midWalCorruption(corruption);
      }
      _walCorruption = corruption;
    }
    if (scan.hadTornTail && !_options.autoRecoverTornTail) {
      throw WalPackCorruptException(
        'Corrupt WAL tail of ${scan.tornBytes} bytes at '
        'offset ${scan.validEndOffset}',
      );
    }

    _recoveredTornBytes += scan.tornBytes;
    if (scan.frames.isEmpty) {
      return SyncUpToDate(seq: _lastSeq);
    }

    for (final frame in scan.frames) {
      _applyFrameInMemory(frame);
      _walEndOffset += frame.frameLength;
    }

    return SyncAppended(
      fromSeq: previousSeq,
      toSeq: _lastSeq,
      frames: List<WalFrame>.unmodifiable(scan.frames),
    );
  }

  Future<void> _compactLocked({
    void Function(CompactBuilder builder)? rewrite,
    int? retainOpsAfterSeq,
  }) async {
    final output = await compactContainer(
      backend: _backend,
      currentSuperblock: _superblock,
      liveChunks: _chunks,
      currentIndexes: _indexes,
      currentWalFrames: _walFrames,
      currentLastSeq: _lastSeq,
      options: _options,
      writerPool: _writerPool,
      rewrite: rewrite,
      retainOpsAfterSeq: retainOpsAfterSeq,
    );
    _superblock = output.superblock;
    _chunks = output.chunks;
    _sortedKeys = SortedKeyIndex.fromSnapshotKeys(output.sortedKeys);
    _indexes = output.indexes;
    _walFrames = output.walFrames;
    _walEndOffset = output.walEndOffset;
    _lastSeq = _walFrames.isEmpty ? _superblock.baseSeq : _walFrames.last.seq;
    _recountWalChunks();
    _hasUnflushedWrites = false;
    _readCache?.clear();
    if (_lockStrategy case final GenerationAwareLockStrategy genLock) {
      genLock.writeGenerationSync(_superblock.generation);
    }
  }

  void _recountWalChunks() {
    var count = 0;
    for (final meta in _chunks.values) {
      if (meta.isInWal) {
        count++;
      }
    }
    _walChunkCount = count;
  }

  void _applyFrameInMemory(WalFrame frame) {
    _walFrames.add(frame);
    final cache = _readCache;
    for (final key in frame.deletedKeys) {
      final removed = _chunks.remove(key);
      if (removed != null && removed.isInWal) {
        _walChunkCount--;
      }
      _sortedKeys.remove(key);
      _indexes.applyChunkDelete(key);
      cache?.remove(key);
    }
    for (final put in frame.putChunks) {
      final previous = _chunks[put.key];
      if (previous == null || !previous.isInWal) {
        _walChunkCount++;
      }
      _chunks[put.key] = put;
      _sortedKeys.add(put.key);
      _indexes.applyChunkPut(
        put.key,
        frame.putIndexes[put.key] ?? ChunkIndexData.empty,
      );
      cache?.remove(put.key);
    }
    _lastSeq = frame.seq;
  }
}

typedef _LoadedContainer = ({
  Superblock superblock,
  Map<String, ChunkMeta> chunks,
  SortedKeyIndex sortedKeys,
  SecondaryIndexStore indexes,
  List<WalFrame> walFrames,
  WalScanResult scan,
  int lastSeq,
});

final class _ChunkReadCache {
  _ChunkReadCache(this.maxBytes);

  final int maxBytes;
  final Map<String, Uint8List> _entries = {};
  var _currentBytes = 0;

  Uint8List? get(String key) {
    final hit = _entries.remove(key);
    if (hit == null) {
      return null;
    }
    _entries[key] = hit;
    return hit;
  }

  Uint8List put(String key, Uint8List raw) {
    final view = raw.asUnmodifiableView();
    final prev = _entries.remove(key);
    if (prev != null) {
      _currentBytes -= prev.length;
    }
    if (view.length > maxBytes) {
      return view;
    }
    _entries[key] = view;
    _currentBytes += view.length;
    while (_currentBytes > maxBytes && _entries.isNotEmpty) {
      final oldestKey = _entries.keys.first;
      final removed = _entries.remove(oldestKey)!;
      _currentBytes -= removed.length;
    }
    return view;
  }

  void remove(String key) {
    final removed = _entries.remove(key);
    if (removed != null) {
      _currentBytes -= removed.length;
    }
  }

  void clear() {
    _entries.clear();
    _currentBytes = 0;
  }
}

Future<void> _initializeEmptyContainer({
  required StorageBackend backend,
  required String? appId,
  required BinaryWriterPool writerPool,
  required LockStrategy lockStrategy,
}) async {
  final initialSb = Superblock.initial(appId: appId);
  final writer = writerPool.acquireInstance(superblockSize);
  final Uint8List sbBytes;
  try {
    sbBytes = encodeSuperblock(initialSb, writer: writer);
  } finally {
    writerPool.releaseInstance(writer);
  }
  await backend.writeSegmentsAt(0, [sbBytes]);
  await backend.flush();
  if (lockStrategy case final GenerationAwareLockStrategy genLock) {
    genLock.writeGenerationSync(initialSb.generation);
  }
}

Future<_LoadedContainer> _loadFullFromBackend({
  required StorageBackend backend,
  required String? expectedAppId,
  required bool autoRecoverTornTail,
  required bool readOnly,
  required WalPackLimits limits,
}) async {
  final fileLength = await backend.length();
  if (fileLength < superblockSize) {
    throw WalPackCorruptException(
      'Truncated container: expected >= $superblockSize bytes, '
      'got $fileLength',
    );
  }

  final sbBytes = await backend.readAt(0, superblockSize);
  final sb = decodeSuperblock(sbBytes);
  if (expectedAppId != null && sb.appId != expectedAppId) {
    throw WalPackAppIdMismatchException(expectedAppId, sb.appId);
  }
  if (sb.walStartOffset > fileLength) {
    throw WalPackCorruptException(
      'Superblock walStartOffset (${sb.walStartOffset}) exceeds file length '
      '($fileLength)',
    );
  }
  if (sb.tocLength > limits.maxTocBytes) {
    throw WalPackCorruptException(
      'Base TOC length (${sb.tocLength}) exceeds maxTocBytes '
      '(${limits.maxTocBytes})',
    );
  }
  if (sb.entryCount > limits.maxEntryCount) {
    throw WalPackCorruptException(
      'Base TOC entryCount (${sb.entryCount}) exceeds maxEntryCount '
      '(${limits.maxEntryCount})',
    );
  }
  if (sb.indexLength > limits.maxBaseIndexBytes) {
    throw WalPackCorruptException(
      'Base Index length (${sb.indexLength}) exceeds maxBaseIndexBytes '
      '(${limits.maxBaseIndexBytes})',
    );
  }

  final chunks = <String, ChunkMeta>{};
  late final SortedKeyIndex sortedKeys;
  late final SecondaryIndexStore indexes;

  if (sb.entryCount > 0) {
    final headerLen = sb.walStartOffset - sb.tocOffset;
    final sectionBytes = await backend.readAt(sb.tocOffset, headerLen);
    final tocBytes = sb.hasBaseIndex
        ? Uint8List.sublistView(sectionBytes, 0, sb.tocLength)
        : sectionBytes;
    final computedTocCrc = crc32c(tocBytes);
    if (computedTocCrc != sb.tocCrc32) {
      throw WalPackCorruptException(
        'Base TOC CRC32-C mismatch: '
        'stored=0x${sb.tocCrc32.toRadixString(16)}, '
        'computed=0x${computedTocCrc.toRadixString(16)}',
      );
    }
    final tocEntries = decodeToc(
      tocBytes,
      sb.entryCount,
      limits: limits,
      expectedTocOffset: sb.tocOffset,
    );
    final keysList = <String>[];
    for (final meta in tocEntries) {
      chunks[meta.key] = meta;
      keysList.add(meta.key);
    }
    sortedKeys = SortedKeyIndex.fromSnapshotKeys(keysList);

    if (sb.hasBaseIndex) {
      final idxBytes = Uint8List.sublistView(sectionBytes, sb.tocLength);
      final computedIdxCrc = crc32c(idxBytes);
      if (computedIdxCrc != sb.indexCrc32) {
        throw WalPackCorruptException(
          'Base Index CRC32-C mismatch: '
          'stored=0x${sb.indexCrc32.toRadixString(16)}, '
          'computed=0x${computedIdxCrc.toRadixString(16)}',
        );
      }
      final decodedIdx = decodeBaseIndex(
        idxBytes,
        tocEntries: tocEntries,
        limits: limits,
      );
      indexes = SecondaryIndexStore.fromBaseIndex(decodedIdx);
    } else {
      indexes = SecondaryIndexStore.empty();
    }
  } else if (sb.tocLength != 0 || sb.hasBaseIndex) {
    throw const WalPackCorruptException(
      'Non-zero tocLength or Base Index for empty entryCount',
    );
  } else {
    sortedKeys = SortedKeyIndex.empty();
    indexes = SecondaryIndexStore.empty();
  }

  final scan = await scanWalTail(
    backend: backend,
    startOffset: sb.walStartOffset,
    fileLength: fileLength,
    expectedStartSeq: sb.baseSeq + 1,
    limits: limits,
  );

  if (scan.corruption case final corruption? when !readOnly) {
    throw _midWalCorruption(corruption);
  }
  if (scan.hadTornTail && !autoRecoverTornTail) {
    throw WalPackCorruptException(
      'Corrupt WAL tail of ${scan.tornBytes} bytes at '
      'offset ${scan.validEndOffset}',
    );
  }

  final walFrames = List<WalFrame>.from(scan.frames);
  var lastSeq = sb.baseSeq;
  for (final frame in walFrames) {
    for (final key in frame.deletedKeys) {
      chunks.remove(key);
      sortedKeys.remove(key);
      indexes.applyChunkDelete(key);
    }
    for (final put in frame.putChunks) {
      chunks[put.key] = put;
      sortedKeys.add(put.key);
      indexes.applyChunkPut(
        put.key,
        frame.putIndexes[put.key] ?? ChunkIndexData.empty,
      );
    }
    lastSeq = frame.seq;
  }

  return (
    superblock: sb,
    chunks: chunks,
    sortedKeys: sortedKeys,
    indexes: indexes,
    walFrames: walFrames,
    scan: scan,
    lastSeq: lastSeq,
  );
}

WalPackCorruptException _midWalCorruption(String corruption) =>
    WalPackCorruptException(
      '$corruption. Refusing to truncate or overwrite the bytes that follow; '
      'open with readOnly: true to salvage the intact prefix',
    );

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

WalPackOptions _withResolvedLock(
  WalPackOptions options,
  LockStrategy lockStrategy,
) => WalPackOptions(
  appId: options.appId,
  expectedAppId: options.expectedAppId,
  createIfMissing: options.createIfMissing,
  readOnly: options.readOnly,
  autoRecoverTornTail: options.autoRecoverTornTail,
  verifyChecksumOnRead: options.verifyChecksumOnRead,
  flushOnCommit: options.flushOnCommit,
  defaultCodecId: options.defaultCodecId,
  minCompressBytes: options.minCompressBytes,
  codecs: options.codecs,
  lockStrategy: lockStrategy,
  compactionPolicy: options.compactionPolicy,
  limits: options.limits,
  readCacheBytes: options.readCacheBytes,
  writerPool: options.writerPool,
  lockTimeout: options.lockTimeout,
);

WalPackOptions _resolveOptions(
  WalPackOptions options, {
  required CodecRegistry codecs,
  required LockStrategy lockStrategy,
  required BinaryWriterPool writerPool,
}) => WalPackOptions(
  appId: options.appId,
  expectedAppId: options.expectedAppId,
  createIfMissing: options.createIfMissing,
  readOnly: options.readOnly,
  autoRecoverTornTail: options.autoRecoverTornTail,
  verifyChecksumOnRead: options.verifyChecksumOnRead,
  flushOnCommit: options.flushOnCommit,
  defaultCodecId: options.defaultCodecId,
  minCompressBytes: options.minCompressBytes,
  codecs: codecs,
  lockStrategy: lockStrategy,
  compactionPolicy: options.compactionPolicy,
  limits: options.limits,
  readCacheBytes: options.readCacheBytes,
  writerPool: writerPool,
  lockTimeout: options.lockTimeout,
);

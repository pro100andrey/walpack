import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pro_binary/pro_binary.dart';

import '../codec/chunk_codec.dart';
import '../format/constants.dart';
import '../format/limits.dart';
import '../format/safe_uint64.dart';
import '../format/secondary_index.dart';
import '../format/toc.dart';
import '../format/wal_frame.dart';
import '../integrity/content_hash.dart';
import '../integrity/crc32c.dart';
import 'index_store.dart' show prefixUpperBound;

/// Returns live committed keys within a range, in sorted order.
typedef LiveKeyRangeLookup =
    List<String> Function({
      String? start,
      String? end,
      bool includeStart,
      bool includeEnd,
    });

bool _sameMap<V>(Map<String, V> current, Map<String, V>? requested) {
  final other = requested ?? const {};
  if (current.length != other.length) {
    return false;
  }
  for (final entry in current.entries) {
    if (!other.containsKey(entry.key) || other[entry.key] != entry.value) {
      return false;
    }
  }
  return true;
}

/// Runs a builder [callback] that must complete synchronously.
///
/// Throws [ArgumentError] if it returned a `Future` (an `async` closure):
/// builder calls made after its first `await` would otherwise be lost.
@internal
void runSyncBuilderCallback<B>(
  void Function(B builder) callback,
  B builder,
  String name,
) {
  final result = callback(builder) as Object?;
  if (result is Future<Object?>) {
    result.ignore();
    throw ArgumentError.value(
      callback,
      name,
      'must be synchronous; async callbacks are not supported',
    );
  }
}

void _validateKeyAndSize({
  required String key,
  required int byteLength,
  required int kind,
  required int flags,
  required WalPackLimits limits,
}) {
  if (key.isEmpty || key.length > limits.maxKeyLength) {
    throw ArgumentError.value(
      key,
      'key',
      'Chunk key length must be in 1..${limits.maxKeyLength}',
    );
  }
  checkWellFormedUtf16(key, 'key');
  if (byteLength > limits.maxChunkRawBytes) {
    throw ArgumentError.value(
      byteLength,
      'data',
      'Payload size ($byteLength) exceeds maxChunkRawBytes '
          '(${limits.maxChunkRawBytes})',
    );
  }
  RangeError.checkValueInInterval(kind, 0, 255, 'kind');
  RangeError.checkValueInInterval(flags, 0, maxChunkFlags, 'flags');
}

ChunkIndexData _validateAndBuildIndexData({
  required Map<String, int>? intIndexes,
  required Map<String, String>? stringIndexes,
  required WalPackLimits limits,
  bool webSafeIntegers = false,
}) {
  final hasInts = intIndexes != null && intIndexes.isNotEmpty;
  final hasStrs = stringIndexes != null && stringIndexes.isNotEmpty;
  if (!hasInts && !hasStrs) {
    return ChunkIndexData.empty;
  }
  if (hasInts) {
    for (final entry in intIndexes.entries) {
      final name = entry.key;
      if (name.isEmpty || name.length > limits.maxKeyLength) {
        throw ArgumentError.value(
          name,
          'intIndexes',
          'Index name length must be in 1..${limits.maxKeyLength}',
        );
      }
      checkWellFormedUtf16(name, 'intIndexes');
      if (webSafeIntegers) {
        checkJsSafeInt(entry.value, 'intIndexes[$name]');
      }
    }
  }
  if (hasStrs) {
    for (final entry in stringIndexes.entries) {
      if (entry.key.isEmpty || entry.key.length > limits.maxKeyLength) {
        throw ArgumentError.value(
          entry.key,
          'stringIndexes',
          'Index name length must be in 1..${limits.maxKeyLength}',
        );
      }
      checkWellFormedUtf16(entry.key, 'stringIndexes');
      if (entry.value.length > limits.maxKeyLength) {
        throw ArgumentError.value(
          entry.value,
          'stringIndexes',
          'Indexed string value length must be <= ${limits.maxKeyLength}',
        );
      }
      checkWellFormedUtf16(entry.value, 'stringIndexes[${entry.key}]');
    }
  }
  return ChunkIndexData(
    intIndexes: hasInts ? Map<String, int>.unmodifiable(intIndexes) : const {},
    stringIndexes: hasStrs
        ? Map<String, String>.unmodifiable(stringIndexes)
        : const {},
  );
}

/// Validates, compresses (if beneficial), and checksums a chunk put.
@internal
PendingChunkPut encodeChunkPut({
  required String key,
  required Uint8List data,
  required int? codecId,
  required int defaultCodecId,
  required int kind,
  required int flags,
  required int minCompressBytes,
  required CodecRegistry codecs,
  required WalPackLimits limits,
  Map<String, int>? intIndexes,
  Map<String, String>? stringIndexes,
  bool webSafeIntegers = false,
  bool computeContentHash = true,
  bool walFrameEntry = true,
}) {
  _validateKeyAndSize(
    key: key,
    byteLength: data.length,
    kind: kind,
    flags: flags,
    limits: limits,
  );
  final indexData = _validateAndBuildIndexData(
    intIndexes: intIndexes,
    stringIndexes: stringIndexes,
    limits: limits,
    webSafeIntegers: webSafeIntegers,
  );

  final requestedCodec = codecId ?? defaultCodecId;
  var actualCodec = codecIdNone;
  var storedBytes = data;

  if (requestedCodec != codecIdNone && data.length >= minCompressBytes) {
    final encoded = codecs.require(requestedCodec).encode(data);
    if (encoded.length < data.length) {
      actualCodec = requestedCodec;
      storedBytes = encoded;
    }
  }

  if (walFrameEntry) {
    checkEntryFitsInFrame(
      what: 'Chunk "$key"',
      indexLen: singlePutFrameIndexLen(key, indexData),
      storedLength: storedBytes.length,
      limits: limits,
    );
  }

  // Copy small uncompressed payloads so reusing a scratch buffer inside a
  // single commit can never corrupt queued entries.
  if (actualCodec == codecIdNone &&
      storedBytes.isNotEmpty &&
      storedBytes.length <= copyPayloadThreshold) {
    storedBytes = Uint8List.fromList(storedBytes);
  }

  final payloadCrc = crc32c(storedBytes);
  final ContentHash contentHash;
  if (!computeContentHash) {
    contentHash = ContentHash.zero;
  } else if (actualCodec == codecIdNone) {
    contentHash = ContentHash.compute(storedBytes, knownCrc32c: payloadCrc);
  } else {
    contentHash = ContentHash.compute(data);
  }

  return PendingChunkPut(
    key: key,
    kind: kind,
    codecId: actualCodec,
    flags: flags,
    rawLength: data.length,
    payloadCrc32: payloadCrc,
    contentHash: contentHash,
    storedBytes: storedBytes,
    indexData: indexData,
  );
}

/// Validates, compresses (if beneficial), and checksums a WAL op write.
@internal
PendingOpWrite encodeOpWrite({
  required int opType,
  required Uint8List payload,
  required int flags,
  required int codecId,
  required int minCompressBytes,
  required CodecRegistry codecs,
  required WalPackLimits limits,
}) {
  RangeError.checkValueInInterval(opType, 0, 65535, 'opType');
  RangeError.checkValueInInterval(flags, 0, 255, 'flags');
  if (payload.length > limits.maxChunkRawBytes) {
    throw ArgumentError.value(
      payload.length,
      'payload',
      'Op payload (${payload.length}) exceeds maxChunkRawBytes '
          '(${limits.maxChunkRawBytes})',
    );
  }

  var actualCodec = codecIdNone;
  var storedBytes = payload;
  if (codecId != codecIdNone && payload.length >= minCompressBytes) {
    final encoded = codecs.require(codecId).encode(payload);
    if (encoded.length < payload.length) {
      actualCodec = codecId;
      storedBytes = encoded;
    }
  }

  checkEntryFitsInFrame(
    what: 'Op payload',
    indexLen: singleOpFrameIndexLen,
    storedLength: storedBytes.length,
    limits: limits,
  );

  if (actualCodec == codecIdNone &&
      storedBytes.isNotEmpty &&
      storedBytes.length <= copyPayloadThreshold) {
    storedBytes = Uint8List.fromList(storedBytes);
  }

  return PendingOpWrite(
    opType: opType,
    flags: flags,
    codecId: actualCodec,
    rawLength: payload.length,
    payloadCrc32: crc32c(storedBytes),
    storedBytes: storedBytes,
  );
}

/// Builder passed to `WalPack.commit()` for queueing atomic chunk puts, chunk
/// deletions, and WAL operation deltas within a single transaction frame.
final class CommitBuilder {
  /// Creates a [CommitBuilder].
  CommitBuilder({
    required CodecRegistry codecs,
    required int defaultCodecId,
    required int minCompressBytes,
    required BinaryWriterPool writerPool,
    required bool Function(String key) existingKeyLookup,
    WalPackLimits limits = const WalPackLimits.standard(),
    ChunkMeta? Function(String key)? existingMetaLookup,
    ChunkIndexData Function(String key)? existingIndexLookup,
    LiveKeyRangeLookup? liveKeysInRange,
    bool webSafeIntegers = false,
    bool computeContentHash = true,
  }) : _codecs = codecs,
       _defaultCodecId = defaultCodecId,
       _minCompressBytes = minCompressBytes,
       _writerPool = writerPool,
       _existingKeyLookup = existingKeyLookup,
       _existingMetaLookup = existingMetaLookup,
       _existingIndexLookup = existingIndexLookup,
       _liveKeysInRange = liveKeysInRange,
       _limits = limits,
       _webSafeIntegers = webSafeIntegers,
       _computeContentHash = computeContentHash;

  final CodecRegistry _codecs;
  final int _defaultCodecId;
  final int _minCompressBytes;
  final BinaryWriterPool _writerPool;
  final bool Function(String key) _existingKeyLookup;
  final ChunkMeta? Function(String key)? _existingMetaLookup;
  final ChunkIndexData Function(String key)? _existingIndexLookup;
  final LiveKeyRangeLookup? _liveKeysInRange;
  final WalPackLimits _limits;
  final bool _webSafeIntegers;
  final bool _computeContentHash;

  final Map<String, PendingChunkPut> _puts = {};
  final Set<String> _deletes = {};
  final List<PendingOpWrite> _ops = [];
  var _sealed = false;

  /// Freezes this builder once the transaction callback has returned.
  ///
  /// Any later mutation (for example from an `async` callback continuing
  /// after an `await`) throws [StateError] instead of being silently dropped.
  @internal
  void seal() => _sealed = true;

  void _ensureMutable() {
    if (_sealed) {
      throw StateError(
        'CommitBuilder used after the commit callback returned; '
        'commit callbacks must be synchronous',
      );
    }
  }

  /// Returns `true` if no puts, deletes, or ops have been queued yet.
  bool get isEmpty => _puts.isEmpty && _deletes.isEmpty && _ops.isEmpty;

  /// Unmodifiable view of queued chunk puts keyed by chunk key.
  Map<String, PendingChunkPut> get pendingPuts => _puts;

  /// Unmodifiable view of queued chunk deletions.
  Set<String> get pendingDeletes => _deletes;

  /// Unmodifiable view of queued WAL operations.
  List<PendingOpWrite> get pendingOps => _ops;

  /// Returns `true` if [key] is currently live taking into account committed
  /// state and earlier calls within this transaction.
  bool containsKey(String key) {
    if (_deletes.contains(key)) {
      return false;
    }
    if (_puts.containsKey(key)) {
      return true;
    }
    return _existingKeyLookup(key);
  }

  /// Stores or overwrites chunk [key] with raw bytes [data].
  ///
  /// When compression is enabled ([codecId] or `defaultCodecId != codecIdNone`)
  /// and `data.length >= minCompressBytes`, the chunk is compressed and stored
  /// compressed only if doing so strictly shrinks the payload; otherwise it
  /// falls back automatically to `codecIdNone`.
  ///
  /// With [skipIfUnchanged], nothing is queued (and `false` is returned) when
  /// the committed chunk already has identical content (`rawLength` and the
  /// 64-bit `contentHash`), `kind`, `flags`, and secondary index values, and
  /// [key] was not touched earlier in this transaction. Useful for autosave.
  /// Payloads larger than 4 KiB stored uncompressed are borrowed zero-copy:
  /// do not mutate [data] until the enclosing `commit()` future completes
  /// (mutating a borrowed buffer before frame assembly throws [StateError]).
  /// Small payloads (`<= 4 KiB`) are copied automatically.
  ///
  /// Returns `true` if the put was queued.
  bool putChunk(
    String key,
    Uint8List data, {
    int? codecId,
    int kind = chunkKindData,
    int flags = 0,
    Map<String, int>? intIndexes,
    Map<String, String>? stringIndexes,
    bool skipIfUnchanged = false,
  }) {
    _ensureMutable();
    if (skipIfUnchanged &&
        _isUnchanged(
          key: key,
          data: data,
          kind: kind,
          flags: flags,
          intIndexes: intIndexes,
          stringIndexes: stringIndexes,
        )) {
      return false;
    }
    final entry = encodeChunkPut(
      key: key,
      data: data,
      codecId: codecId,
      defaultCodecId: _defaultCodecId,
      kind: kind,
      flags: flags,
      minCompressBytes: _minCompressBytes,
      codecs: _codecs,
      limits: _limits,
      intIndexes: intIndexes,
      stringIndexes: stringIndexes,
      webSafeIntegers: _webSafeIntegers,
      computeContentHash: _computeContentHash || skipIfUnchanged,
    );
    _deletes.remove(key);
    _puts[key] = entry;
    return true;
  }

  bool _isUnchanged({
    required String key,
    required Uint8List data,
    required int kind,
    required int flags,
    required Map<String, int>? intIndexes,
    required Map<String, String>? stringIndexes,
  }) {
    if (_puts.containsKey(key) || _deletes.contains(key)) {
      return false;
    }
    final existing = _existingMetaLookup?.call(key);
    if (existing == null ||
        existing.contentHash.isZero ||
        existing.rawLength != data.length ||
        existing.kind != kind ||
        existing.flags != flags) {
      return false;
    }
    final indexData = _existingIndexLookup?.call(key) ?? ChunkIndexData.empty;
    if (!_sameMap(indexData.intIndexes, intIndexes) ||
        !_sameMap(indexData.stringIndexes, stringIndexes)) {
      return false;
    }
    return existing.contentHash == ContentHash.compute(data);
  }

  /// Encodes chunk [key] directly via a pooled `pro_binary` [BinaryWriter] and
  /// queues it in this transaction.
  ///
  /// Returns `true` if queued (see `skipIfUnchanged` on [putChunk]).
  bool putChunkWith(
    String key,
    void Function(BinaryWriter writer) encode, {
    int? codecId,
    int kind = chunkKindData,
    int flags = 0,
    int initialBufferSize = 1024,
    Map<String, int>? intIndexes,
    Map<String, String>? stringIndexes,
    bool skipIfUnchanged = false,
  }) {
    _ensureMutable();
    final writer = _writerPool.acquireInstance(initialBufferSize);
    try {
      encode(writer);
      final raw = writer.takeBytes(copy: true);
      return putChunk(
        key,
        raw,
        codecId: codecId,
        kind: kind,
        flags: flags,
        intIndexes: intIndexes,
        stringIndexes: stringIndexes,
        skipIfUnchanged: skipIfUnchanged,
      );
    } finally {
      _writerPool.releaseInstance(writer);
    }
  }

  /// Stores [data] under [key] only if [key] does not already exist (ideal for
  /// content-addressed asset deduplication such as `asset/<hash>`).
  ///
  /// Returns `true` if the chunk was queued, or `false` if [key] already
  /// exists.
  bool putBlobIfAbsent(
    String key,
    Uint8List data, {
    int? codecId,
    int kind = chunkKindBlob,
    int flags = 0,
    Map<String, int>? intIndexes,
    Map<String, String>? stringIndexes,
  }) {
    _ensureMutable();
    if (containsKey(key)) {
      return false;
    }
    putChunk(
      key,
      data,
      codecId: codecId,
      kind: kind,
      flags: flags,
      intIndexes: intIndexes,
      stringIndexes: stringIndexes,
    );
    return true;
  }

  /// Marks chunk [key] for deletion in this transaction.
  ///
  /// Deleting a key that does not exist (and was not put earlier in this
  /// transaction) queues nothing, so a transaction made only of such deletes
  /// returns `CommitNoOp` without writing a frame.
  void deleteChunk(String key) {
    _ensureMutable();
    if (key.isEmpty || key.length > _limits.maxKeyLength) {
      throw ArgumentError.value(
        key,
        'key',
        'Chunk key length must be in 1..${_limits.maxKeyLength}',
      );
    }
    checkWellFormedUtf16(key, 'key');
    _puts.remove(key);
    if (_existingKeyLookup(key)) {
      _deletes.add(key);
    }
  }

  /// Deletes every live chunk whose key starts with [prefix] (an empty
  /// prefix deletes everything), including chunks put earlier in this
  /// transaction. Atomic with the rest of the transaction, so no key created
  /// concurrently by another process can slip between lookup and delete.
  ///
  /// Returns the number of keys removed.
  int deletePrefix(String prefix) {
    _ensureMutable();
    final end = prefix.isEmpty ? null : prefixUpperBound(prefix);
    return _deleteMatching(
      start: prefix.isEmpty ? null : prefix,
      end: end,
      includeStart: true,
      includeEnd: false,
      pendingMatches: (key) => key.startsWith(prefix),
    );
  }

  /// Deletes every live chunk whose key lies in `[start, end)` (inclusiveness
  /// configurable; `null` bounds are open), including chunks put earlier in
  /// this transaction.
  ///
  /// Returns the number of keys removed.
  int deleteRange({
    String? start,
    String? end,
    bool includeStart = true,
    bool includeEnd = false,
  }) {
    _ensureMutable();
    return _deleteMatching(
      start: start,
      end: end,
      includeStart: includeStart,
      includeEnd: includeEnd,
      pendingMatches: (key) {
        if (start != null) {
          final c = key.compareTo(start);
          if (c < 0 || (c == 0 && !includeStart)) {
            return false;
          }
        }
        if (end != null) {
          final c = key.compareTo(end);
          if (c > 0 || (c == 0 && !includeEnd)) {
            return false;
          }
        }
        return true;
      },
    );
  }

  int _deleteMatching({
    required String? start,
    required String? end,
    required bool includeStart,
    required bool includeEnd,
    required bool Function(String key) pendingMatches,
  }) {
    final lookup = _liveKeysInRange;
    if (lookup == null) {
      throw StateError('Range deletes require a WalPack-bound CommitBuilder');
    }
    var removed = 0;
    for (final key in lookup(
      start: start,
      end: end,
      includeStart: includeStart,
      includeEnd: includeEnd,
    )) {
      if (_deletes.add(key)) {
        _puts.remove(key);
        removed++;
      }
    }
    final pendingKeys = _puts.keys.where(pendingMatches).toList();
    for (final key in pendingKeys) {
      _puts.remove(key);
      if (!_existingKeyLookup(key)) {
        removed++;
      }
    }
    return removed;
  }

  /// Appends an ordered WAL delta operation with arbitrary binary [payload].
  ///
  /// Payloads larger than 4 KiB stored uncompressed are borrowed zero-copy:
  /// do not mutate [payload] until the enclosing `commit()` future completes.
  void appendOp({
    required int opType,
    required Uint8List payload,
    int flags = 0,
    int codecId = codecIdNone,
  }) {
    _ensureMutable();
    _ops.add(
      encodeOpWrite(
        opType: opType,
        payload: payload,
        flags: flags,
        codecId: codecId,
        minCompressBytes: _minCompressBytes,
        codecs: _codecs,
        limits: _limits,
      ),
    );
  }

  /// Encodes an operation payload via a pooled `pro_binary` [BinaryWriter] and
  /// queues it in this transaction.
  void appendOpWith({
    required int opType,
    required void Function(BinaryWriter writer) encode,
    int flags = 0,
    int codecId = codecIdNone,
    int initialBufferSize = 256,
  }) {
    _ensureMutable();
    final writer = _writerPool.acquireInstance(initialBufferSize);
    try {
      encode(writer);
      final raw = writer.takeBytes(copy: true);
      appendOp(
        opType: opType,
        payload: raw,
        flags: flags,
        codecId: codecId,
      );
    } finally {
      _writerPool.releaseInstance(writer);
    }
  }
}

/// Builder passed to `WalPack.compact(rewrite: ...)` to override or prune
/// chunks atomically while rebuilding the Copy-on-Write Base Snapshot.
final class CompactBuilder {
  /// Creates a [CompactBuilder].
  CompactBuilder({
    required CodecRegistry codecs,
    required int defaultCodecId,
    required int minCompressBytes,
    required BinaryWriterPool writerPool,
    WalPackLimits limits = const WalPackLimits.standard(),
    bool webSafeIntegers = false,
    bool computeContentHash = true,
  }) : _codecs = codecs,
       _defaultCodecId = defaultCodecId,
       _minCompressBytes = minCompressBytes,
       _writerPool = writerPool,
       _limits = limits,
       _webSafeIntegers = webSafeIntegers,
       _computeContentHash = computeContentHash;

  final CodecRegistry _codecs;
  final int _defaultCodecId;
  final int _minCompressBytes;
  final BinaryWriterPool _writerPool;
  final WalPackLimits _limits;
  final bool _webSafeIntegers;
  final bool _computeContentHash;

  final _overrides = <String, PendingChunkPut>{};
  final Set<String> _deletes = {};
  var _sealed = false;

  /// Freezes this builder once the rewrite callback has returned.
  @internal
  void seal() => _sealed = true;

  void _ensureMutable() {
    if (_sealed) {
      throw StateError(
        'CompactBuilder used after the rewrite callback returned; '
        'rewrite callbacks must be synchronous',
      );
    }
  }

  /// Overrides or inserts chunk keys in the compacted snapshot.
  Map<String, PendingChunkPut> get overrides => _overrides;

  /// Keys dropped from the compacted snapshot.
  Set<String> get deletes => _deletes;

  /// Writes or replaces chunk [key] directly inside the new Base Snapshot.
  ///
  /// Payloads larger than 4 KiB stored uncompressed are borrowed zero-copy:
  /// do not mutate [data] until the enclosing `compact()` future completes.
  void putChunk(
    String key,
    Uint8List data, {
    int? codecId,
    int kind = chunkKindData,
    int flags = 0,
    Map<String, int>? intIndexes,
    Map<String, String>? stringIndexes,
  }) {
    _ensureMutable();
    final entry = encodeChunkPut(
      key: key,
      data: data,
      codecId: codecId,
      defaultCodecId: _defaultCodecId,
      kind: kind,
      flags: flags,
      minCompressBytes: _minCompressBytes,
      codecs: _codecs,
      limits: _limits,
      intIndexes: intIndexes,
      stringIndexes: stringIndexes,
      webSafeIntegers: _webSafeIntegers,
      computeContentHash: _computeContentHash,
      // Compaction writes into the Base Snapshot, never into a WAL frame.
      walFrameEntry: false,
    );
    _deletes.remove(key);
    _overrides[key] = entry;
  }

  /// Encodes chunk [key] via a pooled `pro_binary` [BinaryWriter] into the
  /// compacted Base Snapshot.
  void putChunkWith(
    String key,
    void Function(BinaryWriter writer) encode, {
    int? codecId,
    int kind = chunkKindData,
    int flags = 0,
    int initialBufferSize = 1024,
    Map<String, int>? intIndexes,
    Map<String, String>? stringIndexes,
  }) {
    _ensureMutable();
    final writer = _writerPool.acquireInstance(initialBufferSize);
    try {
      encode(writer);
      putChunk(
        key,
        writer.takeBytes(copy: true),
        codecId: codecId,
        kind: kind,
        flags: flags,
        intIndexes: intIndexes,
        stringIndexes: stringIndexes,
      );
    } finally {
      _writerPool.releaseInstance(writer);
    }
  }

  /// Removes chunk [key] from the compacted snapshot.
  void deleteChunk(String key) {
    _ensureMutable();
    if (key.isEmpty || key.length > _limits.maxKeyLength) {
      throw ArgumentError.value(
        key,
        'key',
        'Chunk key length must be in 1..${_limits.maxKeyLength}',
      );
    }
    checkWellFormedUtf16(key, 'key');
    _overrides.remove(key);
    _deletes.add(key);
  }
}

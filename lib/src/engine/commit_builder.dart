import 'dart:typed_data';

import 'package:pro_binary/pro_binary.dart';

import '../codec/chunk_codec.dart';
import '../format/constants.dart';
import '../format/wal_frame.dart';
import '../integrity/content_hash.dart';
import '../integrity/crc32c.dart';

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
  }) : _codecs = codecs,
       _defaultCodecId = defaultCodecId,
       _minCompressBytes = minCompressBytes,
       _writerPool = writerPool,
       _existingKeyLookup = existingKeyLookup;

  final CodecRegistry _codecs;
  final int _defaultCodecId;
  final int _minCompressBytes;
  final BinaryWriterPool _writerPool;
  final bool Function(String key) _existingKeyLookup;

  final Map<String, PendingChunkPut> _puts = {};
  final Set<String> _deletes = {};
  final List<PendingOpWrite> _ops = [];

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
  void putChunk(
    String key,
    Uint8List data, {
    int? codecId,
    int kind = chunkKindData,
    int flags = 0,
  }) {
    if (key.isEmpty) {
      throw ArgumentError.value(key, 'key', 'Chunk key must not be empty');
    }
    RangeError.checkValueInInterval(kind, 0, 255, 'kind');
    RangeError.checkValueInInterval(flags, 0, 65535, 'flags');

    final requestedCodec = codecId ?? _defaultCodecId;
    var actualCodec = codecIdNone;
    var storedBytes = data;

    if (requestedCodec != codecIdNone && data.length >= _minCompressBytes) {
      final codec = _codecs.require(requestedCodec);
      final encoded = codec.encode(data);
      if (encoded.length < data.length) {
        actualCodec = requestedCodec;
        storedBytes = encoded;
      }
    }

    final payloadCrc = crc32c(storedBytes);
    final contentHash = actualCodec == codecIdNone
        ? ContentHash.compute(data, knownCrc32c: payloadCrc)
        : ContentHash.compute(data);

    _deletes.remove(key);
    _puts[key] = PendingChunkPut(
      key: key,
      kind: kind,
      codecId: actualCodec,
      flags: flags,
      rawLength: data.length,
      payloadCrc32: payloadCrc,
      contentHash: contentHash,
      storedBytes: storedBytes,
    );
  }

  /// Encodes chunk [key] directly via a pooled `pro_binary` [BinaryWriter] and
  /// queues it in this transaction.
  void putChunkWith(
    String key,
    void Function(BinaryWriter writer) encode, {
    int? codecId,
    int kind = chunkKindData,
    int flags = 0,
    int initialBufferSize = 1024,
  }) {
    final writer = _writerPool.acquireInstance(initialBufferSize);
    try {
      encode(writer);
      final raw = writer.takeBytes(copy: true);
      putChunk(key, raw, codecId: codecId, kind: kind, flags: flags);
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
  }) {
    if (containsKey(key)) {
      return false;
    }
    putChunk(key, data, codecId: codecId, kind: kind, flags: flags);
    return true;
  }

  /// Marks chunk [key] for deletion in this transaction.
  void deleteChunk(String key) {
    if (key.isEmpty) {
      throw ArgumentError.value(key, 'key', 'Chunk key must not be empty');
    }
    _puts.remove(key);
    _deletes.add(key);
  }

  /// Appends an ordered WAL delta operation with arbitrary binary [payload].
  void appendOp({
    required int opType,
    required Uint8List payload,
    int flags = 0,
    int codecId = codecIdNone,
  }) {
    RangeError.checkValueInInterval(opType, 0, 65535, 'opType');
    RangeError.checkValueInInterval(flags, 0, 255, 'flags');

    var actualCodec = codecIdNone;
    var storedBytes = payload;
    if (codecId != codecIdNone && payload.length >= _minCompressBytes) {
      final encoded = _codecs.require(codecId).encode(payload);
      if (encoded.length < payload.length) {
        actualCodec = codecId;
        storedBytes = encoded;
      }
    }

    _ops.add(
      PendingOpWrite(
        opType: opType,
        flags: flags,
        codecId: actualCodec,
        rawLength: payload.length,
        storedBytes: storedBytes,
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
  }) : _codecs = codecs,
       _defaultCodecId = defaultCodecId,
       _minCompressBytes = minCompressBytes,
       _writerPool = writerPool;

  final CodecRegistry _codecs;
  final int _defaultCodecId;
  final int _minCompressBytes;
  final BinaryWriterPool _writerPool;

  final _overrides = <String, PendingChunkPut>{};
  final Set<String> _deletes = {};

  /// Overrides or inserts chunk keys in the compacted snapshot.
  Map<String, PendingChunkPut> get overrides => _overrides;

  /// Keys dropped from the compacted snapshot.
  Set<String> get deletes => _deletes;

  /// Writes or replaces chunk [key] directly inside the new Base Snapshot.
  void putChunk(
    String key,
    Uint8List data, {
    int? codecId,
    int kind = chunkKindData,
    int flags = 0,
  }) {
    if (key.isEmpty) {
      throw ArgumentError.value(key, 'key', 'Chunk key must not be empty');
    }
    RangeError.checkValueInInterval(kind, 0, 255, 'kind');
    RangeError.checkValueInInterval(flags, 0, 65535, 'flags');

    final requestedCodec = codecId ?? _defaultCodecId;
    var actualCodec = codecIdNone;
    var storedBytes = data;

    if (requestedCodec != codecIdNone && data.length >= _minCompressBytes) {
      final encoded = _codecs.require(requestedCodec).encode(data);
      if (encoded.length < data.length) {
        actualCodec = requestedCodec;
        storedBytes = encoded;
      }
    }

    final payloadCrc = crc32c(storedBytes);
    final contentHash = actualCodec == codecIdNone
        ? ContentHash.compute(data, knownCrc32c: payloadCrc)
        : ContentHash.compute(data);

    _deletes.remove(key);
    _overrides[key] = PendingChunkPut(
      key: key,
      kind: kind,
      codecId: actualCodec,
      flags: flags,
      rawLength: data.length,
      payloadCrc32: payloadCrc,
      contentHash: contentHash,
      storedBytes: storedBytes,
    );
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
  }) {
    final writer = _writerPool.acquireInstance(initialBufferSize);
    try {
      encode(writer);
      putChunk(
        key,
        writer.takeBytes(copy: true),
        codecId: codecId,
        kind: kind,
        flags: flags,
      );
    } finally {
      _writerPool.releaseInstance(writer);
    }
  }

  /// Removes chunk [key] from the compacted snapshot.
  void deleteChunk(String key) {
    if (key.isEmpty) {
      throw ArgumentError.value(key, 'key', 'Chunk key must not be empty');
    }
    _overrides.remove(key);
    _deletes.add(key);
  }
}

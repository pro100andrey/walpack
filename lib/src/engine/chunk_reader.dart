import 'dart:typed_data';

import '../backend/storage_backend.dart';
import '../codec/chunk_codec.dart';
import '../errors.dart';
import '../format/limits.dart';
import '../format/toc.dart';
import '../integrity/crc32c.dart';

const _readCoalesceMaxGap = 4096;
const int _readCoalesceMaxSpan = 256 * 1024;

/// Bounded-memory LRU cache of decoded, read-only chunk byte views.
final class ChunkReadCache {
  /// Creates a [ChunkReadCache] holding at most [maxBytes] of decoded chunks.
  ChunkReadCache(this.maxBytes);

  /// Maximum total bytes retained in memory.
  final int maxBytes;

  final _entries = <String, Uint8List>{};
  var _currentBytes = 0;

  /// Looks up [key] and promotes it to most-recently-used.
  Uint8List? get(String key) {
    final hit = _entries.remove(key);
    if (hit == null) {
      return null;
    }
    _entries[key] = hit;
    return hit;
  }

  /// Stores [raw] under [key] (as an unmodifiable view), evicting oldest
  /// entries if needed, and returns the read-only view.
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

  /// Removes [key] if cached.
  void remove(String key) {
    final removed = _entries.remove(key);
    if (removed != null) {
      _currentBytes -= removed.length;
    }
  }

  /// Evicts all entries.
  void clear() {
    _entries.clear();
    _currentBytes = 0;
  }
}

/// Reads and decodes a single chunk described by [meta] from [backend].
Future<Uint8List> readAndDecodeChunk({
  required StorageBackend backend,
  required CodecRegistry codecs,
  required WalPackLimits limits,
  required bool verifyChecksumOnRead,
  required ChunkMeta meta,
  bool forceVerifyChecksum = false,
}) async {
  if (meta.rawLength > limits.maxChunkRawBytes) {
    throw WalPackCorruptException(
      'Chunk "${meta.key}" rawLength (${meta.rawLength}) exceeds '
      'maxChunkRawBytes (${limits.maxChunkRawBytes})',
    );
  }
  final stored = meta.storedLength == 0
      ? Uint8List(0)
      : await backend.readAt(meta.offset, meta.storedLength);

  return decodeStoredChunk(
    codecs: codecs,
    limits: limits,
    verifyChecksumOnRead: verifyChecksumOnRead,
    meta: meta,
    stored: stored,
    forceVerifyChecksum: forceVerifyChecksum,
  );
}

/// Verifies CRC32-C (when enabled) and decodes [stored] bytes for [meta].
Uint8List decodeStoredChunk({
  required CodecRegistry codecs,
  required WalPackLimits limits,
  required bool verifyChecksumOnRead,
  required ChunkMeta meta,
  required Uint8List stored,
  bool forceVerifyChecksum = false,
  bool copyIfUncompressed = false,
}) {
  if (meta.rawLength > limits.maxChunkRawBytes) {
    throw WalPackCorruptException(
      'Chunk "${meta.key}" rawLength (${meta.rawLength}) exceeds '
      'maxChunkRawBytes (${limits.maxChunkRawBytes})',
    );
  }
  if (forceVerifyChecksum || verifyChecksumOnRead) {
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
  return codecs.require(meta.codecId).decode(stored, meta.rawLength);
}

/// Reads and decodes [misses] sorted by file offset, coalescing nearby chunks
/// into contiguous reads and populating [result] and [cache].
Future<void> readChunksCoalesced({
  required StorageBackend backend,
  required CodecRegistry codecs,
  required WalPackLimits limits,
  required bool verifyChecksumOnRead,
  required List<ChunkMeta> misses,
  required Map<String, Uint8List> result,
  required ChunkReadCache? cache,
}) async {
  misses.sort((a, b) => a.offset.compareTo(b.offset));
  var idx = 0;
  while (idx < misses.length) {
    final first = misses[idx];
    if (first.storedLength == 0 || first.storedLength >= _readCoalesceMaxSpan) {
      final raw = await readAndDecodeChunk(
        backend: backend,
        codecs: codecs,
        limits: limits,
        verifyChecksumOnRead: verifyChecksumOnRead,
        meta: first,
      );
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
      final raw = await readAndDecodeChunk(
        backend: backend,
        codecs: codecs,
        limits: limits,
        verifyChecksumOnRead: verifyChecksumOnRead,
        meta: first,
      );
      result[first.key] = cache != null
          ? cache.put(first.key, raw)
          : raw.asUnmodifiableView();
    } else {
      final spanBytes = await backend.readAt(spanStart, spanEnd - spanStart);
      for (var k = idx; k < endIdx; k++) {
        final meta = misses[k];
        final rel = meta.offset - spanStart;
        final storedView = Uint8List.sublistView(
          spanBytes,
          rel,
          rel + meta.storedLength,
        );
        final raw = decodeStoredChunk(
          codecs: codecs,
          limits: limits,
          verifyChecksumOnRead: verifyChecksumOnRead,
          meta: meta,
          stored: storedView,
          copyIfUncompressed: true,
        );
        result[meta.key] = cache != null
            ? cache.put(meta.key, raw)
            : raw.asUnmodifiableView();
      }
    }
    idx = endIdx;
  }
}

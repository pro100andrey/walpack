import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pro_binary/pro_binary.dart';

import '../backend/storage_backend.dart';
import '../codec/chunk_codec.dart';
import '../errors.dart';
import '../format/constants.dart';
import '../format/secondary_index.dart';
import '../format/superblock.dart';
import '../format/toc.dart';
import '../format/wal_frame.dart';
import '../integrity/crc32c.dart';
import '../integrity/walpack_id.dart';
import 'commit_builder.dart';
import 'index_store.dart';
import 'options.dart';

final _zeroSuperblock = Uint8List(superblockSize);
final _zeroPad = Uint8List(8);

/// Result returned by [compactContainer] after atomic replacement completes.
@immutable
final class CompactionOutput {
  /// Creates a [CompactionOutput].
  const CompactionOutput({
    required this.superblock,
    required this.chunks,
    required this.sortedKeys,
    required this.indexes,
    required this.walFrames,
    required this.walEndOffset,
  });

  /// Updated Superblock for the newly compacted generation.
  final Superblock superblock;

  /// Updated live chunk map pointing into the new compacted snapshot.
  final Map<String, ChunkMeta> chunks;

  /// Sorted live primary keys matching the compacted Base TOC order.
  final List<String> sortedKeys;

  /// Updated live secondary indexes for the compacted snapshot.
  final SecondaryIndexStore indexes;

  /// Retained WAL frames (usually empty unless `retainOpsAfterSeq` was set).
  final List<WalFrame> walFrames;

  /// Byte offset of the end of the compacted container.
  final int walEndOffset;
}

/// Rebuilds the container via Copy-on-Write (`atomicReplace`), streaming
/// unchanged live chunks in bounded slices without decompression or
/// recompression, pruning overwritten/deleted chunks, and advancing
/// `generation`.
Future<CompactionOutput> compactContainer({
  required StorageBackend backend,
  required Superblock currentSuperblock,
  required Map<String, ChunkMeta> liveChunks,
  required SecondaryIndexStore currentIndexes,
  required List<WalFrame> currentWalFrames,
  required int currentLastSeq,
  required WalPackOptions options,
  required BinaryWriterPool writerPool,
  void Function(CompactBuilder builder)? rewrite,
  int? retainOpsAfterSeq,
  WalPackId? nextContainerId,
  WalPackId? nextSnapshotId,
  void Function()? onBeforeSwap,
  void Function()? onAfterSwap,
}) async {
  final codecs = options.codecs;
  if (codecs == null) {
    throw StateError('WalPackOptions.codecs must be resolved before compact');
  }

  CompactBuilder? compactBuilder;
  if (rewrite != null) {
    compactBuilder = CompactBuilder(
      codecs: codecs,
      defaultCodecId: options.defaultCodecId,
      minCompressBytes: options.minCompressBytes,
      writerPool: writerPool,
      limits: options.limits,
      webSafeIntegers: options.webSafeIntegers,
      computeContentHash: options.computeContentHash,
    );
    try {
      runSyncBuilderCallback(rewrite, compactBuilder, 'rewrite');
    } finally {
      compactBuilder.seal();
    }
  }

  final overrides =
      compactBuilder?.overrides ?? const <String, PendingChunkPut>{};
  final deletes = compactBuilder?.deletes ?? const <String>{};

  final keySet = <String>{...liveChunks.keys, ...overrides.keys}
    ..removeAll(deletes);
  final sortedKeys = keySet.toList()..sort();

  if (sortedKeys.length > options.limits.maxEntryCount) {
    throw StateError(
      'Compacted entry count (${sortedKeys.length}) exceeds maxEntryCount '
      '(${options.limits.maxEntryCount})',
    );
  }

  void verifyBorrowedOverrides() {
    for (final override in overrides.values) {
      if (override.codecId == codecIdNone &&
          override.storedBytes.length > copyPayloadThreshold) {
        final currentCrc = crc32c(override.storedBytes);
        if (currentCrc != override.payloadCrc32) {
          throw StateError(
            'Payload buffer for chunk "${override.key}" was mutated before '
            'compaction completed',
          );
        }
      }
    }
  }

  verifyBorrowedOverrides();

  // Determine which trailing op frames (if any) should remain in the WAL tail.
  final retainedFramesSource = <WalFrame>[];
  var newBaseSeq = currentLastSeq;
  if (retainOpsAfterSeq != null && retainOpsAfterSeq < currentLastSeq) {
    final effectiveCutoff = retainOpsAfterSeq < currentSuperblock.baseSeq
        ? currentSuperblock.baseSeq
        : retainOpsAfterSeq;
    final candidates = currentWalFrames
        .where((frame) => frame.seq > effectiveCutoff)
        .toList();
    if (candidates.any((frame) => frame.ops.isNotEmpty)) {
      retainedFramesSource.addAll(candidates);
      newBaseSeq = effectiveCutoff;
    }
  }

  // Read any retained op stored bytes BEFORE `atomicReplace` swaps handles.
  final retainedPendingFrames = <({int seq, List<PendingOpWrite> ops})>[];
  for (final frame in retainedFramesSource) {
    final pendingOps = <PendingOpWrite>[];
    for (final op in frame.ops) {
      final stored = op.storedLength == 0
          ? Uint8List(0)
          : await backend.readAt(op.fileOffset, op.storedLength);
      final computedOpCrc = crc32c(stored);
      if (computedOpCrc != op.payloadCrc32) {
        throw WalPackCorruptException(
          'Retained WAL op in seq ${frame.seq} CRC32-C mismatch during '
          'compaction: stored=0x${op.payloadCrc32.toRadixString(16)}, '
          'computed=0x${computedOpCrc.toRadixString(16)}',
        );
      }
      pendingOps.add(
        PendingOpWrite(
          opType: op.opType,
          flags: op.flags,
          codecId: op.codecId,
          rawLength: op.rawLength,
          payloadCrc32: op.payloadCrc32,
          storedBytes: stored,
        ),
      );
    }
    retainedPendingFrames.add((seq: frame.seq, ops: pendingOps));
  }

  late Superblock newSuperblock;
  late SecondaryIndexStore nextIndexes;
  final newChunks = <String, ChunkMeta>{};
  final newWalFrames = <WalFrame>[];
  var newWalEndOffset = superblockSize;

  Future<void> buildCompacted(StorageBackend temp) async {
    newChunks.clear();
    newWalFrames.clear();

    // Reserve superblock bytes so offsets stay contiguous on all OSes.
    await temp.writeSegmentsAt(0, [_zeroSuperblock]);
    var cursor = superblockSize;
    final snapshotMetas = <ChunkMeta>[];

    // Chunks are laid out in key order (so prefix/range reads stay
    // contiguous), but small pass-through chunks are fetched per window with
    // offset-sorted coalesced reads and written as batched segments instead
    // of one read + write per chunk.
    final out = _SegmentBatch(temp);
    var windowStart = 0;
    while (windowStart < sortedKeys.length) {
      var windowEnd = windowStart;
      var windowBytes = 0;
      final smallMetas = <ChunkMeta>[];
      while (windowEnd < sortedKeys.length &&
          windowEnd - windowStart < _windowMaxKeys &&
          windowBytes < _windowMaxBytes) {
        final key = sortedKeys[windowEnd];
        if (!overrides.containsKey(key)) {
          final meta = liveChunks[key]!;
          if (meta.storedLength > 0 && meta.storedLength <= _smallChunkMax) {
            smallMetas.add(meta);
            windowBytes += meta.storedLength;
          }
        }
        windowEnd++;
      }
      final loaded = await _readCoalesced(backend, smallMetas);

      for (var k = windowStart; k < windowEnd; k++) {
        final key = sortedKeys[k];
        final aligned = align8(cursor);
        final pad = aligned - cursor;
        if (pad > 0) {
          out.add(cursor, Uint8List.sublistView(_zeroPad, 0, pad));
          cursor = aligned;
        }

        final override = overrides[key];
        final ChunkMeta nextMeta;
        if (override != null) {
          if (override.storedBytes.isNotEmpty) {
            out.add(cursor, override.storedBytes);
          }
          nextMeta = ChunkMeta(
            key: override.key,
            kind: override.kind,
            codecId: override.codecId,
            flags: override.flags,
            offset: cursor,
            storedLength: override.storedBytes.length,
            rawLength: override.rawLength,
            payloadCrc32: override.payloadCrc32,
            contentHash: override.contentHash,
            isInWal: false,
          );
          cursor += override.storedBytes.length;
        } else {
          final oldMeta = liveChunks[key]!;
          final small = loaded[key];
          if (small != null) {
            out.add(cursor, small);
          } else if (oldMeta.storedLength > 0) {
            await out.flush();
            if (backend case final FastCopyStorageBackend fastSource) {
              await fastSource.copyRangeTo(
                sourceOffset: oldMeta.offset,
                length: oldMeta.storedLength,
                dest: temp,
                destOffset: cursor,
              );
            } else {
              await _streamCopyRawChunk(
                source: backend,
                dest: temp,
                sourceOffset: oldMeta.offset,
                destOffset: cursor,
                length: oldMeta.storedLength,
              );
            }
          }
          nextMeta = oldMeta.copyForSnapshot(newOffset: cursor);
          cursor += oldMeta.storedLength;
        }

        snapshotMetas.add(nextMeta);
        newChunks[key] = nextMeta;
        if (out.pendingBytes >= _batchFlushBytes) {
          await out.flush();
        }
      }
      windowStart = windowEnd;
    }
    await out.flush();

    final tocOffset = align8(cursor);
    final tocPad = tocOffset - cursor;
    if (tocPad > 0) {
      await temp.writeSegmentsAt(
        cursor,
        [Uint8List.sublistView(_zeroPad, 0, tocPad)],
      );
      cursor = tocOffset;
    }

    // `acquireInstance` rejects a zero size (empty snapshot after deletes).
    final tocWriter = writerPool.acquireInstance(
      snapshotMetas.length * 48 + 64,
    );
    final Uint8List tocBytes;
    try {
      tocBytes = encodeToc(snapshotMetas, writer: tocWriter);
    } finally {
      writerPool.releaseInstance(tocWriter);
    }

    if (snapshotMetas.length > options.limits.maxEntryCount) {
      throw StateError(
        'Compacted entry count (${snapshotMetas.length}) exceeds '
        'maxEntryCount (${options.limits.maxEntryCount})',
      );
    }
    if (tocBytes.length > options.limits.maxTocBytes) {
      throw StateError(
        'Compacted Base TOC (${tocBytes.length} bytes) exceeds maxTocBytes '
        '(${options.limits.maxTocBytes})',
      );
    }

    if (tocBytes.isNotEmpty) {
      await temp.writeSegmentsAt(tocOffset, [tocBytes]);
    }
    final tocCrc = tocBytes.isEmpty ? 0 : crc32c(tocBytes);

    nextIndexes = currentIndexes.isEmpty && overrides.isEmpty
        ? SecondaryIndexStore.empty()
        : currentIndexes.clone();
    if (!nextIndexes.isEmpty || overrides.isNotEmpty) {
      for (final deletedKey in deletes) {
        nextIndexes.applyChunkDelete(deletedKey);
      }
      for (final override in overrides.values) {
        nextIndexes.applyChunkPut(override.key, override.indexData);
      }
    }

    var indexBytes = Uint8List(0);
    if (!nextIndexes.isEmpty && sortedKeys.isNotEmpty) {
      final keyToOrdinal = <String, int>{};
      for (var i = 0; i < sortedKeys.length; i++) {
        keyToOrdinal[sortedKeys[i]] = i;
      }
      final exported = nextIndexes.exportForCompaction(keyToOrdinal);
      if (exported.intIndexes.isNotEmpty || exported.stringIndexes.isNotEmpty) {
        final idxWriter = writerPool.acquireInstance(
          sortedKeys.length * 16 + 64,
        );
        try {
          indexBytes = encodeBaseIndex(
            intIndexes: exported.intIndexes,
            stringIndexes: exported.stringIndexes,
            writer: idxWriter,
          );
        } finally {
          writerPool.releaseInstance(idxWriter);
        }
      }
    }

    if (indexBytes.length > options.limits.maxBaseIndexBytes) {
      throw StateError(
        'Compacted Base Index (${indexBytes.length} bytes) exceeds '
        'maxBaseIndexBytes (${options.limits.maxBaseIndexBytes})',
      );
    }

    final indexOffset = tocOffset + tocBytes.length;
    if (indexBytes.isNotEmpty) {
      await temp.writeSegmentsAt(indexOffset, [indexBytes]);
    }
    final indexCrc = indexBytes.isEmpty ? 0 : crc32c(indexBytes);
    final walStartOffset = indexOffset + indexBytes.length;

    var walCursor = walStartOffset;
    for (final retained in retainedPendingFrames) {
      final encoded = buildCommitFrameSegments(
        seq: retained.seq,
        fileOffset: walCursor,
        ops: retained.ops,
        puts: const [],
        deletes: const [],
        writerPool: writerPool,
        limits: options.limits,
      );
      await temp.writeSegmentsAt(walCursor, encoded.segments);
      walCursor += encoded.totalBytes;
      newWalFrames.add(encoded.frame);
    }
    newWalEndOffset = walCursor;

    final resolvedContainerId =
        nextContainerId ??
        (currentSuperblock.containerId.isZero
            ? WalPackId.random()
            : currentSuperblock.containerId);
    var resolvedSnapshotId = nextSnapshotId ?? WalPackId.random();
    while (resolvedSnapshotId == currentSuperblock.snapshotId) {
      resolvedSnapshotId = WalPackId.random();
    }

    newSuperblock = Superblock(
      formatVersion: walPackFormatVersion,
      compatFlags: indexBytes.isEmpty ? 0 : superblockFlagHasBaseIndex,
      appId: currentSuperblock.appId,
      indexLength: indexBytes.length,
      indexCrc32: indexCrc,
      generation: currentSuperblock.generation + 1,
      tocOffset: tocOffset,
      tocLength: tocBytes.length,
      tocCrc32: tocCrc,
      walStartOffset: walStartOffset,
      baseSeq: newBaseSeq,
      entryCount: snapshotMetas.length,
      containerId: resolvedContainerId,
      snapshotId: resolvedSnapshotId,
    );

    final sbWriter = writerPool.acquireInstance(superblockSize);
    final Uint8List sbBytes;
    try {
      sbBytes = encodeSuperblock(newSuperblock, writer: sbWriter);
    } finally {
      writerPool.releaseInstance(sbWriter);
    }
    // Re-check borrowed > 4 KiB override buffers after all async reads/writes
    // so a mutation across `await` gaps never gets swapped into the snapshot.
    verifyBorrowedOverrides();

    await temp.writeSegmentsAt(0, [sbBytes]);
  }

  if (backend case final AtomicSwapLifecycleBackend hookBackend) {
    await hookBackend.atomicReplaceWithHooks(
      buildCompacted,
      onBeforeSwap: onBeforeSwap,
      onAfterSwap: onAfterSwap,
    );
  } else {
    await backend.atomicReplace((temp) async {
      await buildCompacted(temp);
      onBeforeSwap?.call();
    });
    onAfterSwap?.call();
  }

  return CompactionOutput(
    superblock: newSuperblock,
    chunks: newChunks,
    sortedKeys: sortedKeys,
    indexes: nextIndexes,
    walFrames: newWalFrames,
    walEndOffset: newWalEndOffset,
  );
}

/// Chunks at most this large are batched during compaction; larger ones are
/// streamed individually.
const int _smallChunkMax = 64 * 1024;

/// Maximum keys / stored bytes of small chunks gathered per read window.
const _windowMaxKeys = 1024;
const int _windowMaxBytes = 1024 * 1024;

/// Coalescing bounds for window reads (gap between chunks, total span).
const int _coalesceMaxGap = 64 * 1024;
const int _coalesceMaxSpan = 1024 * 1024;

/// Pending output bytes that trigger a batched write.
const int _batchFlushBytes = 1024 * 1024;

/// Reads [metas] with offset-sorted coalesced reads and returns zero-copy
/// views of each chunk's stored bytes keyed by chunk key.
Future<Map<String, Uint8List>> _readCoalesced(
  StorageBackend source,
  List<ChunkMeta> metas,
) async {
  final result = <String, Uint8List>{};
  if (metas.isEmpty) {
    return result;
  }
  metas.sort((a, b) => a.offset.compareTo(b.offset));
  var i = 0;
  while (i < metas.length) {
    final spanStart = metas[i].offset;
    var spanEnd = spanStart + metas[i].storedLength;
    var j = i + 1;
    while (j < metas.length) {
      final next = metas[j];
      final nextEnd = next.offset + next.storedLength;
      if (next.offset - spanEnd > _coalesceMaxGap ||
          nextEnd - spanStart > _coalesceMaxSpan) {
        break;
      }
      if (nextEnd > spanEnd) {
        spanEnd = nextEnd;
      }
      j++;
    }
    final span = await source.readAt(spanStart, spanEnd - spanStart);
    for (var k = i; k < j; k++) {
      final meta = metas[k];
      final rel = meta.offset - spanStart;
      result[meta.key] = Uint8List.sublistView(
        span,
        rel,
        rel + meta.storedLength,
      );
    }
    i = j;
  }
  return result;
}

/// Accumulates contiguous output segments and writes them with a single
/// vectored `writeSegmentsAt` call.
final class _SegmentBatch {
  _SegmentBatch(this._dest);

  final StorageBackend _dest;
  final _segments = <Uint8List>[];
  var _start = 0;
  var pendingBytes = 0;

  void add(int offset, Uint8List bytes) {
    if (_segments.isEmpty) {
      _start = offset;
    }
    assert(offset == _start + pendingBytes, 'segments must be contiguous');
    _segments.add(bytes);
    pendingBytes += bytes.length;
  }

  Future<void> flush() async {
    if (_segments.isEmpty) {
      return;
    }
    await _dest.writeSegmentsAt(_start, List<Uint8List>.of(_segments));
    _segments.clear();
    pendingBytes = 0;
  }
}

Future<void> _streamCopyRawChunk({
  required StorageBackend source,
  required StorageBackend dest,
  required int sourceOffset,
  required int destOffset,
  required int length,
}) async {
  var copied = 0;
  while (copied < length) {
    final rem = length - copied;
    final take = rem > streamingCopyBufferSize ? streamingCopyBufferSize : rem;
    final slice = await source.readAt(sourceOffset + copied, take);
    await dest.writeSegmentsAt(destOffset + copied, [slice]);
    copied += take;
  }
}

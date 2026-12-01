import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:pro_binary/pro_binary.dart';

import '../backend/storage_backend.dart';
import '../format/constants.dart';
import '../format/secondary_index.dart';
import '../format/superblock.dart';
import '../format/toc.dart';
import '../format/wal_frame.dart';
import '../integrity/crc32c.dart';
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
      pendingOps.add(
        PendingOpWrite(
          opType: op.opType,
          flags: op.flags,
          codecId: op.codecId,
          rawLength: op.rawLength,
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

  await backend.atomicReplace((temp) async {
    newChunks.clear();
    newWalFrames.clear();

    // Reserve 64 header bytes so offsets stay contiguous on all OSes.
    await temp.writeSegmentsAt(0, [_zeroSuperblock]);
    var cursor = superblockSize;
    final snapshotMetas = <ChunkMeta>[];

    for (final key in sortedKeys) {
      final aligned = align8(cursor);
      final pad = aligned - cursor;
      if (pad > 0) {
        await temp.writeSegmentsAt(cursor, [
          Uint8List.sublistView(_zeroPad, 0, pad),
        ]);
        cursor = aligned;
      }

      final override = overrides[key];
      final ChunkMeta nextMeta;
      if (override != null) {
        if (override.storedBytes.isNotEmpty) {
          await temp.writeSegmentsAt(cursor, [override.storedBytes]);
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
        nextMeta = oldMeta.copyForSnapshot(newOffset: cursor);
        cursor += oldMeta.storedLength;
      }

      snapshotMetas.add(nextMeta);
      newChunks[key] = nextMeta;
    }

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

    newSuperblock = Superblock(
      formatVersion: walPackFormatVersion,
      flags: indexBytes.isEmpty ? 0 : superblockFlagHasBaseIndex,
      appId: currentSuperblock.appId,
      indexCrc32: indexCrc,
      generation: currentSuperblock.generation + 1,
      tocOffset: tocOffset,
      tocLength: tocBytes.length,
      tocCrc32: tocCrc,
      walStartOffset: walStartOffset,
      baseSeq: newBaseSeq,
      entryCount: snapshotMetas.length,
    );

    final sbWriter = writerPool.acquireInstance(superblockSize);
    final Uint8List sbBytes;
    try {
      sbBytes = encodeSuperblock(newSuperblock, writer: sbWriter);
    } finally {
      writerPool.releaseInstance(sbWriter);
    }
    await temp.writeSegmentsAt(0, [sbBytes]);
  });

  return CompactionOutput(
    superblock: newSuperblock,
    chunks: newChunks,
    sortedKeys: sortedKeys,
    indexes: nextIndexes,
    walFrames: newWalFrames,
    walEndOffset: newWalEndOffset,
  );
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

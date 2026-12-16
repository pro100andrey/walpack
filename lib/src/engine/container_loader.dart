import 'dart:typed_data';

import 'package:pro_binary/pro_binary.dart';

import '../backend/storage_backend.dart';
import '../errors.dart';
import '../format/constants.dart';
import '../format/limits.dart';
import '../format/secondary_index.dart';
import '../format/superblock.dart';
import '../format/toc.dart';
import '../format/wal_frame.dart';
import '../integrity/crc32c.dart';
import 'container_state.dart';
import 'index_store.dart';
import 'wal_scanner.dart';

/// Returns a descriptive error if [sb] violates [limits] or [fileLength], or
/// `null` if valid. Shared between container open/reload and
/// `verifyIntegrity()`.
String? validateSuperblockAgainstLimits({
  required Superblock sb,
  required int fileLength,
  required WalPackLimits limits,
}) {
  if (sb.walStartOffset > fileLength) {
    return 'Superblock walStartOffset (${sb.walStartOffset}) exceeds file '
        'length ($fileLength)';
  }
  if (sb.tocLength > limits.maxTocBytes) {
    return 'Base TOC length (${sb.tocLength}) exceeds maxTocBytes '
        '(${limits.maxTocBytes})';
  }
  if (sb.entryCount > limits.maxEntryCount) {
    return 'Base TOC entryCount (${sb.entryCount}) exceeds maxEntryCount '
        '(${limits.maxEntryCount})';
  }
  if (sb.indexLength > limits.maxBaseIndexBytes) {
    return 'Base Index length (${sb.indexLength}) exceeds maxBaseIndexBytes '
        '(${limits.maxBaseIndexBytes})';
  }
  if (sb.entryCount == 0 &&
      (sb.tocLength != 0 || sb.hasBaseIndex || sb.indexLength != 0)) {
    return 'Non-zero tocLength or Base Index for empty entryCount';
  }
  if (sb.entryCount > 0 && sb.tocLength == 0) {
    return 'Zero tocLength for non-empty entryCount (${sb.entryCount})';
  }
  return null;
}

/// Formats a mid-WAL / sealed-frame corruption error message.
WalPackCorruptException midWalCorruption(String corruption) =>
    WalPackCorruptException(
      '$corruption. Refusing to truncate or overwrite the bytes that follow; '
      'open with readOnly: true to salvage the intact prefix',
    );

/// Initializes a freshly created empty container with an initial v2
/// [Superblock] and updates lock-file generation state.
Future<void> initializeEmptyContainer({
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
  writeLockStateForSuperblock(lockStrategy, initialSb);
}

/// Reads and decodes the superblock at offset `0`, checking magic and format
/// version BEFORE rejecting files shorter than [superblockSize] so legacy
/// (e.g. 64-byte `WLPK` v1) containers surface
/// [WalPackUnsupportedVersionException] instead of [WalPackCorruptException].
Future<Superblock> readAndDecodeSuperblock(
  StorageBackend backend,
  int fileLength, {
  String context = 'container',
}) async {
  if (fileLength < 6) {
    throw WalPackCorruptException(
      'Truncated $context: expected >= $superblockSize bytes, got $fileLength',
    );
  }
  final readLen = fileLength < superblockSize ? fileLength : superblockSize;
  final sbBytes = await backend.readAt(0, readLen);
  return decodeSuperblock(sbBytes);
}

/// Loads and validates the Superblock, Base TOC, optional Base Index, and WAL
/// tail from [backend].
Future<LoadedContainer> loadFullFromBackend({
  required StorageBackend backend,
  required String? expectedAppId,
  required bool autoRecoverTornTail,
  required bool readOnly,
  required WalPackLimits limits,
}) async {
  final fileLength = await backend.length();
  final sb = await readAndDecodeSuperblock(backend, fileLength);
  if (expectedAppId != null && sb.appId != expectedAppId) {
    throw WalPackAppIdMismatchException(expectedAppId, sb.appId);
  }
  final sbError = validateSuperblockAgainstLimits(
    sb: sb,
    fileLength: fileLength,
    limits: limits,
  );
  if (sbError != null) {
    throw WalPackCorruptException(sbError);
  }

  final chunks = <String, ChunkMeta>{};
  late final SortedKeyIndex sortedKeys;
  late final SecondaryIndexStore indexes;

  if (sb.entryCount > 0) {
    final readLen = sb.tocLength + (sb.hasBaseIndex ? sb.indexLength : 0);
    final sectionBytes = await backend.readAt(sb.tocOffset, readLen);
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
      final idxBytes = Uint8List.sublistView(
        sectionBytes,
        sb.tocLength,
        sb.tocLength + sb.indexLength,
      );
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
    throw midWalCorruption(corruption);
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

/// Checks whether [lockStrategy]'s persisted generation and snapshot identity
/// state matches [superblock] (including any unfinished two-phase pending
/// generation).
bool lockStateNeedsSync(LockStrategy lockStrategy, Superblock superblock) {
  if (lockStrategy case final SnapshotIdentityLockStrategy snapLock) {
    final state = snapLock.readSnapshotStateSync();
    return state.committed != superblock.generation ||
        state.pending != superblock.generation ||
        state.containerId != superblock.containerId ||
        state.snapshotId != superblock.snapshotId;
  }
  return false;
}

/// Persists [superblock]'s generation and snapshot identity into
/// [lockStrategy] while holding an exclusive lock.
void writeLockStateForSuperblock(
  LockStrategy lockStrategy,
  Superblock superblock,
) {
  if (lockStrategy case final SnapshotIdentityLockStrategy snapLock) {
    snapLock.writeSnapshotStateSync(
      committed: superblock.generation,
      pending: superblock.generation,
      containerId: superblock.containerId,
      snapshotId: superblock.snapshotId,
    );
  }
}

/// Acquires an exclusive lock to truncate any torn WAL tail (quarantining a
/// `COMT`-sealed CRC-invalid tail into `<path>.torn.<seq>` first) and/or
/// synchronize the lock file's generation state with the container's
/// superblock.
Future<
  ({
    LoadedContainer loaded,
    int recoveredTornBytes,
    int quarantinedTornBytes,
    String? quarantinedTailPath,
  })
>
healTornTailAndSyncLockGeneration({
  required StorageBackend backend,
  required LockStrategy lockStrategy,
  required bool hasCrossProcessLocks,
  required LoadedContainer current,
  required String? expectedAppId,
  required bool autoRecoverTornTail,
  required WalPackLimits limits,
}) => lockStrategy.withExclusiveLock(() async {
  if (hasCrossProcessLocks) {
    await backend.reopen();
  }
  final latestLen = await backend.length();
  final recheck = await loadFullFromBackend(
    backend: backend,
    expectedAppId: expectedAppId,
    autoRecoverTornTail: autoRecoverTornTail,
    readOnly: false,
    limits: limits,
  );
  final recovered = recheck.scan.tornBytes;
  var quarantinedBytes = 0;
  String? quarantinedPath;
  var active = recheck;
  if (recheck.scan.hadTornTail && recheck.scan.validEndOffset < latestLen) {
    if (recheck.scan.sealedTornSeq case final sealedSeq?) {
      if (backend case final QuarantineStorageBackend qBackend) {
        quarantinedPath = await qBackend.quarantineTornTail(
          offset: recheck.scan.validEndOffset,
          length: recheck.scan.tornBytes,
          seq: sealedSeq,
        );
        if (quarantinedPath != null) {
          quarantinedBytes = recheck.scan.tornBytes;
        }
      }
    }
    await backend.truncate(recheck.scan.validEndOffset);
    await backend.flush();
    active = await loadFullFromBackend(
      backend: backend,
      expectedAppId: expectedAppId,
      autoRecoverTornTail: autoRecoverTornTail,
      readOnly: false,
      limits: limits,
    );
  }
  if (lockStateNeedsSync(lockStrategy, active.superblock)) {
    writeLockStateForSuperblock(lockStrategy, active.superblock);
  }
  return (
    loaded: active,
    recoveredTornBytes: recovered,
    quarantinedTornBytes: quarantinedBytes,
    quarantinedTailPath: quarantinedPath,
  );
});

import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../backend/async_mutex.dart';
import '../backend/storage_backend.dart';
import '../errors.dart';
import 'posix_fs.dart';

const _smallSegmentThreshold = 4096;
const _stagingBufferLimit = 16384;
const int _hybridSyncThreshold = 256 * 1024;
const int _fastCopyBufferSize = 512 * 1024;

/// I/O execution strategy for [IoStorageBackend].
enum IoMode {
  /// Executes small and medium reads and writes (`<= 256 KiB`) synchronously
  /// on the calling isolate to avoid Dart VM thread-pool hops while keeping
  /// large I/O and `flush()` asynchronous.
  hybrid,

  /// Executes all file I/O synchronously.
  sync,

  /// Executes all file I/O asynchronously via `dart:io`'s IO thread pool.
  async,
}

/// Opens a native [IoStorageBackend] for [path].
Future<StorageBackend> openNativeFileBackend(
  String path, {
  required bool createIfMissing,
  required bool readOnly,
}) => IoStorageBackend.open(
  path,
  createIfMissing: createIfMissing,
  readOnly: readOnly,
);

/// Native `dart:io` [StorageBackend] built on [RandomAccessFile].
///
/// Features:
/// - Serializes underlying [RandomAccessFile] operations via an internal mutex
///   so concurrent shared readers never trigger `dart:io`'s pending-async-op
///   error or corrupt the file cursor.
/// - Tracks the current file cursor (`_knownPos`) to skip redundant
///   `setPosition` syscalls during sequential WAL appends and compaction.
/// - Runs operations `<= 256 KiB` synchronously in [IoMode.hybrid] to
///   avoid Dart VM IO thread-pool roundtrips while delegating large transfers
///   and `flush()` cleanly.
/// - Coalesces small adjacent write segments (`<= 4 KiB`) into a single syscall
///   buffer while writing large borrowed payloads directly without copying.
/// - Streams chunks during compaction via a reusable 512 KiB buffer
///   ([copyRangeTo]).
/// - Performs Copy-on-Write [atomicReplace] / [atomicReplaceWithHooks] using a
///   mode-restricted sibling temp file, explicit `flush()`, and OS `rename()`.
final class IoStorageBackend
    implements
        FastCopyStorageBackend,
        TransientHandleStorageBackend,
        AtomicSwapLifecycleBackend,
        QuarantineStorageBackend {
  IoStorageBackend._(
    this.path,
    this._raf, {
    required this.readOnly,
    required this.ioMode,
    required this.keepHandleOpen,
  });

  /// Opens [path] as an [IoStorageBackend].
  ///
  /// When [keepHandleOpen] is omitted, defaults to `true` on POSIX and `false`
  /// on Windows (closing the file handle between operations so an external
  /// process's `compact()` `rename()` never hits Windows sharing violations).
  ///
  /// Throws [WalPackNotFoundException] when the file does not exist and
  /// [createIfMissing] is `false` (or when [readOnly] is `true`).
  static Future<IoStorageBackend> open(
    String path, {
    required bool createIfMissing,
    required bool readOnly,
    IoMode ioMode = .hybrid,
    bool? keepHandleOpen,
  }) async {
    final file = File(path);
    final exists = file.existsSync();
    if (!exists && (!createIfMissing || readOnly)) {
      throw WalPackNotFoundException(path);
    }
    if (!exists && !file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }

    final keepOpen = keepHandleOpen ?? !Platform.isWindows;
    return IoStorageBackend._(
      path,
      null,
      readOnly: readOnly,
      ioMode: ioMode,
      keepHandleOpen: keepOpen,
    ).._needsDirectorySync = !exists;
  }

  /// Filesystem path of the container file.
  final String path;

  /// Whether this backend was opened read-only.
  final bool readOnly;

  /// I/O mode controlling sync vs async execution thresholds.
  final IoMode ioMode;

  /// Whether the OS [RandomAccessFile] descriptor stays open between calls.
  final bool keepHandleOpen;

  @override
  bool get reopensOnEachAccess => !keepHandleOpen;

  final _ioMutex = AsyncMutex();
  RandomAccessFile? _raf;
  var _darwinSyncFd = -1;
  Uint8List? _stagingBuffer;
  var _closed = false;
  var _tempCounter = 0;
  var _knownPos = -1;

  /// Set while a freshly created file's directory entry is not yet durable.
  var _needsDirectorySync = false;

  /// Internal helper used by sibling temp-file builders (`backupToFile`) to
  /// skip unnecessary directory fsync before the final `rename()`.
  @internal
  void disableInitialDirectorySync() {
    _needsDirectorySync = false;
  }

  RandomAccessFile _requireOpen() {
    if (_closed) {
      throw StateError('IoStorageBackend ($path) is closed');
    }
    final raf = _raf;
    if (raf != null) {
      return raf;
    }
    final opened = File(
      path,
    ).openSync(mode: readOnly ? FileMode.read : FileMode.append);
    _raf = opened;
    if (!readOnly && _darwinSyncFd < 0) {
      _darwinSyncFd = PosixFs.openDarwinSyncFd(resolveReplaceTarget(path));
    }
    _knownPos = -1;
    return opened;
  }

  void _closeDarwinSyncFd() {
    final fd = _darwinSyncFd;
    if (fd >= 0) {
      _darwinSyncFd = -1;
      PosixFs.closeFd(fd);
    }
  }

  void _releaseIfTransient() {
    if (!keepHandleOpen) {
      final raf = _raf;
      _raf = null;
      _knownPos = -1;
      _closeDarwinSyncFd();
      raf?.closeSync();
    }
  }

  bool _useSyncForSize(int bytes) => switch (ioMode) {
    .sync => true,
    .hybrid => bytes <= _hybridSyncThreshold,
    .async => false,
  };

  void _seekSync(RandomAccessFile raf, int offset) {
    if (_knownPos != offset) {
      raf.setPositionSync(offset);
      _knownPos = offset;
    }
  }

  Future<void> _seekAsync(RandomAccessFile raf, int offset) async {
    if (_knownPos != offset) {
      await raf.setPosition(offset);
      _knownPos = offset;
    }
  }

  @override
  Future<int> length() => _ioMutex.synchronized(() async {
    final raf = _requireOpen();
    try {
      return ioMode != .async ? raf.lengthSync() : await raf.length();
    } finally {
      _releaseIfTransient();
    }
  });

  @override
  Future<Uint8List> readAt(int offset, int length) {
    if (offset < 0 || length < 0) {
      return Future<Uint8List>.error(
        RangeError('Negative offset ($offset) or length ($length)'),
      );
    }
    if (length == 0) {
      return Future<Uint8List>.value(Uint8List(0));
    }
    return _ioMutex.synchronized(() async {
      final raf = _requireOpen();
      try {
        final Uint8List bytes;
        if (_useSyncForSize(length)) {
          _seekSync(raf, offset);
          bytes = raf.readSync(length);
        } else {
          await _seekAsync(raf, offset);
          bytes = await raf.read(length);
        }
        if (bytes.length != length) {
          _knownPos = -1;
          throw RangeError(
            'Short read at offset $offset: requested $length, '
            'got ${bytes.length}',
          );
        }
        _knownPos = offset + length;
        return bytes;
      } on Object {
        _knownPos = -1;
        rethrow;
      } finally {
        _releaseIfTransient();
      }
    });
  }

  @override
  Future<void> writeSegmentsAt(int offset, List<Uint8List> segments) {
    if (readOnly) {
      return Future<void>.error(const WalPackReadOnlyException());
    }
    if (offset < 0) {
      return Future<void>.error(
        RangeError.value(offset, 'offset', 'Must be non-negative'),
      );
    }
    if (segments.isEmpty) {
      return Future<void>.value();
    }

    var totalBytes = 0;
    for (final seg in segments) {
      totalBytes += seg.length;
    }
    if (totalBytes == 0) {
      return Future<void>.value();
    }

    return _ioMutex.synchronized(() async {
      final raf = _requireOpen();
      try {
        if (_useSyncForSize(totalBytes)) {
          _writeSegmentsSync(raf, offset, segments, totalBytes);
        } else {
          await _writeSegmentsAsync(raf, offset, segments, totalBytes);
        }
      } on Object {
        _knownPos = -1;
        rethrow;
      } finally {
        _releaseIfTransient();
      }
    });
  }

  void _writeSegmentsSync(
    RandomAccessFile raf,
    int offset,
    List<Uint8List> segments,
    int totalBytes,
  ) {
    _seekSync(raf, offset);
    if (segments.length == 1) {
      raf.writeFromSync(segments.first);
      _knownPos = offset + totalBytes;
      return;
    }

    var staging = _stagingBuffer;
    var stagedLen = 0;

    void flushStaging() {
      if (staging != null && stagedLen > 0) {
        raf.writeFromSync(staging, 0, stagedLen);
        stagedLen = 0;
      }
    }

    for (final seg in segments) {
      if (seg.isEmpty) {
        continue;
      }
      if (seg.length <= _smallSegmentThreshold) {
        if (staging != null && stagedLen + seg.length > staging.length) {
          flushStaging();
        }
        staging ??= _stagingBuffer ??= Uint8List(_stagingBufferLimit);
        staging.setRange(stagedLen, stagedLen + seg.length, seg);
        stagedLen += seg.length;
      } else {
        flushStaging();
        raf.writeFromSync(seg);
      }
    }
    flushStaging();
    _knownPos = offset + totalBytes;
  }

  Future<void> _writeSegmentsAsync(
    RandomAccessFile raf,
    int offset,
    List<Uint8List> segments,
    int totalBytes,
  ) async {
    await _seekAsync(raf, offset);
    if (segments.length == 1) {
      await raf.writeFrom(segments.first);
      _knownPos = offset + totalBytes;
      return;
    }

    var staging = _stagingBuffer;
    var stagedLen = 0;

    Future<void> flushStaging() async {
      if (staging != null && stagedLen > 0) {
        await raf.writeFrom(staging, 0, stagedLen);
        stagedLen = 0;
      }
    }

    for (final seg in segments) {
      if (seg.isEmpty) {
        continue;
      }
      if (seg.length <= _smallSegmentThreshold) {
        if (staging != null && stagedLen + seg.length > staging.length) {
          await flushStaging();
        }
        staging ??= _stagingBuffer ??= Uint8List(_stagingBufferLimit);
        staging.setRange(stagedLen, stagedLen + seg.length, seg);
        stagedLen += seg.length;
      } else {
        await flushStaging();
        await raf.writeFrom(seg);
      }
    }

    await flushStaging();
    _knownPos = offset + totalBytes;
  }

  @override
  Future<void> copyRangeTo({
    required int sourceOffset,
    required int length,
    required StorageBackend dest,
    required int destOffset,
  }) async {
    if (sourceOffset < 0 || length < 0 || destOffset < 0) {
      throw RangeError(
        'Negative copy argument: sourceOffset=$sourceOffset, '
        'length=$length, destOffset=$destOffset',
      );
    }
    if (length == 0) {
      return;
    }
    // Stream in bounded chunks holding only ONE backend's _ioMutex at a time
    // so concurrent bidirectional copies can never ABBA-deadlock.
    final copyBufSize = length < _fastCopyBufferSize
        ? length
        : _fastCopyBufferSize;
    final buffer = Uint8List(copyBufSize);
    final useAsync = ioMode == .async;
    var copied = 0;

    while (copied < length) {
      final rem = length - copied;
      final take = rem > copyBufSize ? copyBufSize : rem;
      final readOffset = sourceOffset + copied;
      await _ioMutex.synchronized(() async {
        final raf = _requireOpen();
        try {
          if (useAsync) {
            await _seekAsync(raf, readOffset);
          } else {
            _seekSync(raf, readOffset);
          }
          final read = useAsync
              ? await raf.readInto(buffer, 0, take)
              : raf.readIntoSync(buffer, 0, take);
          if (read != take) {
            _throwShortCopyRead(readOffset, take, read);
          }
          _knownPos = readOffset + read;
        } on Object {
          _knownPos = -1;
          rethrow;
        } finally {
          _releaseIfTransient();
        }
      });
      await dest.writeSegmentsAt(
        destOffset + copied,
        [Uint8List.sublistView(buffer, 0, take)],
      );
      copied += take;
    }
  }

  Never _throwShortCopyRead(int offset, int expected, int actual) {
    _knownPos = -1;
    throw RangeError(
      'Short copy read at $offset: expected $expected, got $actual',
    );
  }

  @override
  Future<void> truncate(int newLength) {
    if (newLength < 0) {
      return Future<void>.error(
        RangeError.value(newLength, 'newLength', 'Must be non-negative'),
      );
    }
    if (readOnly) {
      return Future<void>.error(const WalPackReadOnlyException());
    }
    return _ioMutex.synchronized(() async {
      final raf = _requireOpen();
      try {
        _knownPos = -1;
        if (ioMode != .async) {
          raf.truncateSync(newLength);
        } else {
          await raf.truncate(newLength);
        }
      } finally {
        _releaseIfTransient();
      }
    });
  }

  @override
  Future<void> flush() {
    if (readOnly) {
      return Future<void>.value();
    }
    return _ioMutex.synchronized(() async {
      final raf = _requireOpen();
      try {
        if (ioMode == .sync) {
          raf.flushSync();
          if (_darwinSyncFd >= 0) {
            PosixFs.syncFd(_darwinSyncFd);
          }
        } else {
          await raf.flush();
          if (_darwinSyncFd >= 0) {
            await PosixFs.syncFdAsync(_darwinSyncFd);
          }
        }
        if (_needsDirectorySync) {
          final dir = File(path).absolute.parent.path;
          if (ioMode == .sync) {
            PosixFs.syncDirectory(dir);
          } else {
            await PosixFs.syncDirectoryAsync(dir);
          }
          _needsDirectorySync = false;
        }
      } finally {
        _releaseIfTransient();
      }
    });
  }

  @override
  Future<void> atomicReplace(
    Future<void> Function(StorageBackend temp) buildTemp,
  ) => atomicReplaceWithHooks(buildTemp);

  @override
  Future<void> atomicReplaceWithHooks(
    Future<void> Function(StorageBackend temp) buildTemp, {
    void Function()? onBeforeSwap,
    void Function()? onAfterSwap,
  }) async {
    if (readOnly) {
      throw const WalPackReadOnlyException();
    }
    if (_closed) {
      throw StateError('IoStorageBackend ($path) is closed');
    }

    // Replace the real file behind a symlink instead of the link itself.
    final targetPath = resolveReplaceTarget(path);
    _sweepStaleCompactionTemps(targetPath);
    final originalMode = readPermissionBits(targetPath);

    final tempPath = '$targetPath.compact.$pid.${_tempCounter++}.tmp';
    final tempFile = File(tempPath);
    // Create the temp file born with 0600 (and exact original mode while still
    // empty) so restricted containers are never exposed with 0644 permissions.
    PosixFs.createPrivateTempFile(tempPath, mode: originalMode);

    final tempBackend = await IoStorageBackend.open(
      tempPath,
      createIfMissing: true,
      readOnly: false,
      ioMode: ioMode,
      keepHandleOpen: true,
    );
    // The temp name never needs to be durable: only the rename below does.
    tempBackend._needsDirectorySync = false;

    var swapped = false;
    try {
      await buildTemp(tempBackend);
      await tempBackend.flush();
      await tempBackend.close();
      if (originalMode != null) {
        PosixFs.chmod(tempPath, originalMode);
      }

      await _ioMutex.synchronized(() async {
        final oldRaf = _raf;
        _knownPos = -1;
        _closeDarwinSyncFd();
        onBeforeSwap?.call();
        if (Platform.isWindows || !keepHandleOpen) {
          _raf = null;
          if (oldRaf != null) {
            await oldRaf.close();
          }
          await tempFile.rename(targetPath);
          swapped = true;
          onAfterSwap?.call();
          if (keepHandleOpen) {
            _raf = await File(path).open(mode: FileMode.append);
            _darwinSyncFd = PosixFs.openDarwinSyncFd(targetPath);
          }
        } else {
          await tempFile.rename(targetPath);
          swapped = true;
          onAfterSwap?.call();
          _raf = null;
          if (oldRaf != null) {
            try {
              await oldRaf.close();
            } on Object {
              // Closing the replaced descriptor must not report swap failure.
            }
          }
          _raf = await File(path).open(mode: FileMode.append);
          _darwinSyncFd = PosixFs.openDarwinSyncFd(targetPath);
        }
        // Make the rename itself durable before reporting success.
        final dir = File(targetPath).absolute.parent.path;
        if (ioMode == .sync) {
          PosixFs.syncDirectory(dir);
        } else {
          await PosixFs.syncDirectoryAsync(dir);
        }
        _needsDirectorySync = false;
      });
    } on Object {
      _knownPos = -1;
      try {
        if (!tempBackend._closed) {
          await tempBackend.close();
        }
      } on Object {
        // Ignore secondary cleanup error.
      }
      if (!swapped) {
        try {
          if (tempFile.existsSync()) {
            tempFile.deleteSync();
          }
        } on Object {
          // Ignore secondary cleanup error.
        }
      }
      rethrow;
    }
  }

  @override
  Future<String?> quarantineTornTail({
    required int offset,
    required int length,
    required int seq,
  }) async {
    if (readOnly || length <= 0) {
      return null;
    }
    if (_closed) {
      throw StateError('IoStorageBackend ($path) is closed');
    }
    final targetPath = resolveReplaceTarget(path);
    final originalMode = readPermissionBits(targetPath);
    var destPath = '$targetPath.torn.$seq';
    var suffix = 1;
    while (FileSystemEntity.typeSync(destPath, followLinks: false) !=
        FileSystemEntityType.notFound) {
      destPath = '$targetPath.torn.$seq.${suffix++}';
    }

    final tempPath = '$destPath.tmp.$pid.${_tempCounter++}';
    final tempFile = File(tempPath);
    PosixFs.createPrivateTempFile(tempPath, mode: originalMode);
    final destBackend = await IoStorageBackend.open(
      tempPath,
      createIfMissing: true,
      readOnly: false,
      ioMode: ioMode,
      keepHandleOpen: true,
    );
    destBackend._needsDirectorySync = false;

    var renamed = false;
    try {
      await copyRangeTo(
        sourceOffset: offset,
        length: length,
        dest: destBackend,
        destOffset: 0,
      );
      await destBackend.flush();
      await destBackend.close();
      if (originalMode != null) {
        PosixFs.chmod(tempPath, originalMode);
      }
      await tempFile.rename(destPath);
      renamed = true;
      final dir = File(destPath).absolute.parent.path;
      if (ioMode == .sync) {
        PosixFs.syncDirectory(dir);
      } else {
        await PosixFs.syncDirectoryAsync(dir);
      }
      return destPath;
    } on Object {
      try {
        if (!destBackend._closed) {
          await destBackend.close();
        }
      } on Object {
        // Ignore secondary cleanup error.
      }
      if (!renamed) {
        try {
          if (tempFile.existsSync()) {
            tempFile.deleteSync();
          }
        } on Object {
          // Ignore secondary cleanup error.
        }
      }
      rethrow;
    }
  }

  @override
  Future<void> reopen() => _ioMutex.synchronized(() async {
    if (_closed) {
      throw StateError('IoStorageBackend ($path) is closed');
    }
    final oldRaf = _raf;
    _knownPos = -1;
    _closeDarwinSyncFd();
    final mode = readOnly ? FileMode.read : FileMode.append;
    if (ioMode != .async) {
      _raf = keepHandleOpen ? File(path).openSync(mode: mode) : null;
      if (!readOnly && keepHandleOpen) {
        _darwinSyncFd = PosixFs.openDarwinSyncFd(resolveReplaceTarget(path));
      }
      oldRaf?.closeSync();
      return;
    }
    _raf = keepHandleOpen ? await File(path).open(mode: mode) : null;
    if (!readOnly && keepHandleOpen) {
      _darwinSyncFd = PosixFs.openDarwinSyncFd(resolveReplaceTarget(path));
    }
    if (oldRaf != null) {
      await oldRaf.close();
    }
  });

  @override
  Future<void> close() => _ioMutex.synchronized(() async {
    if (_closed) {
      return;
    }
    _closed = true;
    _knownPos = -1;
    _closeDarwinSyncFd();
    final raf = _raf;
    _raf = null;
    if (raf != null) {
      if (ioMode != .async) {
        raf.closeSync();
      } else {
        await raf.close();
      }
    }
  });
}

/// Resolves [path] to its symlink target when [path] is a symlink.
@internal
String resolveReplaceTarget(String path) {
  try {
    if (FileSystemEntity.isLinkSync(path)) {
      return File(path).resolveSymbolicLinksSync();
    }
  } on Object {
    // Fall back to the literal path.
  }
  return path;
}

/// Reads POSIX permission bits (`st_mode & 0o777`) of [path], or `null` on
/// Windows or when missing.
@internal
int? readPermissionBits(String path) {
  if (Platform.isWindows) {
    return null;
  }
  try {
    final stat = File(path).statSync();
    if (stat.type == FileSystemEntityType.notFound) {
      return null;
    }
    return stat.mode & 0x1FF;
  } on Object {
    return null;
  }
}

/// Minimum age (time since last write) before a POSIX compaction temp file
/// whose owner PID looks dead may be swept.
///
/// `kill(pid, 0)` only sees this PID namespace and host: a peer compacting
/// from another container or NFS client can look dead while it is still
/// writing. A live compaction rewrites its temp continuously, so a temp left
/// untouched this long is safe to treat as orphaned.
const _compactionTempGracePeriod = Duration(minutes: 10);

/// Deletes `<target>.compact.<pid>.<n>.tmp` files orphaned by a crashed
/// process: on POSIX the owner PID must be confirmed dead (`ESRCH`) AND the
/// file must be untouched for [_compactionTempGracePeriod]; on Windows the
/// file must be older than 24h. Never touches temp files that are still being
/// written.
void _sweepStaleCompactionTemps(String targetPath) {
  try {
    final target = File(targetPath).absolute;
    final dir = target.parent;
    final sep = Platform.pathSeparator;
    final base = target.path.substring(target.path.lastIndexOf(sep) + 1);
    final pattern = RegExp(
      '^${RegExp.escape(base)}\\.compact\\.(\\d+)\\.\\d+\\.tmp\$',
    );
    final now = DateTime.now();
    final staleCutoff = now.subtract(
      Platform.isWindows
          ? const Duration(hours: 24)
          : _compactionTempGracePeriod,
    );
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is! File) {
        continue;
      }
      final name = entity.path.substring(entity.path.lastIndexOf(sep) + 1);
      final match = pattern.firstMatch(name);
      if (match == null) {
        continue;
      }
      final ownerPid = int.tryParse(match.group(1)!);
      if (ownerPid == null) {
        continue;
      }
      final idleLongEnough = entity.statSync().modified.isBefore(staleCutoff);
      final canDelete =
          idleLongEnough &&
          (Platform.isWindows || PosixFs.isProcessDefinitelyDead(ownerPid));
      if (!canDelete) {
        continue;
      }
      try {
        entity.deleteSync();
      } on Object {
        // Ignore files we cannot remove.
      }
    }
  } on Object {
    // Sweeping is best-effort housekeeping.
  }
}

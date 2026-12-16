import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../backend/async_mutex.dart';
import '../backend/storage_backend.dart';
import '../errors.dart';
import 'file_lock_strategy.dart' show canonicalizePath;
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
        QuarantineStorageBackend,
        PathIdentityStorageBackend,
        WatchableStorageBackend {
  IoStorageBackend._(
    this.path,
    this._raf, {
    required this.readOnly,
    required this.ioMode,
    required this.keepHandleOpen,
    required bool allowInitialCreate,
  }) : _allowInitialCreate = allowInitialCreate && !readOnly,
       _utf8PathNul = _encodePathNul(path);

  static Uint8List _encodePathNul(String path) {
    final encoded = utf8.encode(path);
    return Uint8List(encoded.length + 1)..setRange(0, encoded.length, encoded);
  }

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
      allowInitialCreate: createIfMissing && !readOnly,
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
  final Uint8List _utf8PathNul;
  final _baselineStat = PathStatSnapshot();
  final _probeStat = PathStatSnapshot();
  final _checkedStat = PathStatSnapshot();
  RandomAccessFile? _raf;
  var _darwinSyncFd = -1;
  Uint8List? _stagingBuffer;
  var _hasBaselineStat = false;
  var _hasCheckedStat = false;
  var _allowInitialCreate = false;
  var _hasOpenedOnce = false;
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

  void _probePathStat() =>
      PosixFs.statPath(path, _probeStat, utf8PathNul: _utf8PathNul);

  void _captureBaselineStat() {
    _probePathStat();
    if (_probeStat.exists) {
      _baselineStat.copyFrom(_probeStat);
      _hasBaselineStat = true;
      _hasCheckedStat = false;
    }
  }

  void _recordSelfMutationStat() {
    _probePathStat();
    if (!_probeStat.exists) {
      return;
    }
    if (!_hasBaselineStat) {
      _baselineStat.copyFrom(_probeStat);
      _hasBaselineStat = true;
      _hasCheckedStat = false;
      return;
    }
    // Never overwrite `_baselineStat.dev/ino` if an external `mv` replaced the
    // path with a different inode while our handle was open.
    if (!_baselineStat.hasInode ||
        !_probeStat.hasInode ||
        (_probeStat.dev == _baselineStat.dev &&
            _probeStat.ino == _baselineStat.ino)) {
      _baselineStat
        ..size = _probeStat.size
        ..mtimeSec = _probeStat.mtimeSec
        ..mtimeNsec = _probeStat.mtimeNsec
        ..ctimeSec = _probeStat.ctimeSec
        ..ctimeNsec = _probeStat.ctimeNsec;
      _hasCheckedStat = false;
    }
  }

  void _releaseOpenHandleSync() {
    _knownPos = -1;
    _closeDarwinSyncFd();
    final raf = _raf;
    _raf = null;
    try {
      raf?.closeSync();
    } on Object {
      // Best-effort cleanup of stale descriptor.
    }
  }

  RandomAccessFile _requireOpen({bool allowCreate = false}) {
    if (_closed) {
      throw StateError('IoStorageBackend ($path) is closed');
    }
    final raf = _raf;
    if (raf != null) {
      return raf;
    }
    final canCreate = allowCreate && _allowInitialCreate && !_hasOpenedOnce;
    if (!canCreate) {
      _probePathStat();
      if (!_probeStat.exists) {
        throw WalPackNotFoundException(path);
      }
    } else {
      final file = File(path);
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
    }
    final RandomAccessFile opened;
    try {
      opened = File(
        path,
      ).openSync(mode: readOnly ? FileMode.read : FileMode.append);
    } on PathNotFoundException {
      throw WalPackNotFoundException(path);
    }
    _raf = opened;
    _hasOpenedOnce = true;
    _allowInitialCreate = false;
    if (!_hasBaselineStat) {
      _captureBaselineStat();
    }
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
    if (_closed) {
      throw StateError('IoStorageBackend ($path) is closed');
    }
    if (_raf == null && _allowInitialCreate && !_hasOpenedOnce) {
      _probePathStat();
      if (!_probeStat.exists) {
        return 0;
      }
    }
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
      final raf = _requireOpen(allowCreate: true);
      try {
        if (_useSyncForSize(totalBytes)) {
          _writeSegmentsSync(raf, offset, segments, totalBytes);
        } else {
          await _writeSegmentsAsync(raf, offset, segments, totalBytes);
        }
        _recordSelfMutationStat();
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
      final raf = _requireOpen(allowCreate: true);
      try {
        _knownPos = -1;
        if (ioMode != .async) {
          raf.truncateSync(newLength);
        } else {
          await raf.truncate(newLength);
        }
        _recordSelfMutationStat();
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
        _recordSelfMutationStat();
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
        _hasOpenedOnce = true;
        _allowInitialCreate = false;
        _captureBaselineStat();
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
  Future<PathIdentityStatus> checkPathIdentity() => _ioMutex.synchronized(() {
    if (_closed) {
      throw StateError('IoStorageBackend ($path) is closed');
    }
    _probePathStat();
    if (!_probeStat.exists) {
      _hasCheckedStat = false;
      // Release any unlinked descriptor so the process does not hold deleted
      // inodes indefinitely while waiting for a replacement file.
      _releaseOpenHandleSync();
      return Future<PathIdentityStatus>.value(.missing);
    }
    _checkedStat.copyFrom(_probeStat);
    _hasCheckedStat = true;
    if (!_hasBaselineStat) {
      return Future<PathIdentityStatus>.value(.inodeChanged);
    }
    if (_baselineStat.hasInode &&
        _probeStat.hasInode &&
        (_probeStat.dev != _baselineStat.dev ||
            _probeStat.ino != _baselineStat.ino)) {
      return Future<PathIdentityStatus>.value(.inodeChanged);
    }
    if (_probeStat.size != _baselineStat.size ||
        _probeStat.mtimeSec != _baselineStat.mtimeSec ||
        _probeStat.mtimeNsec != _baselineStat.mtimeNsec ||
        _probeStat.ctimeSec != _baselineStat.ctimeSec ||
        _probeStat.ctimeNsec != _baselineStat.ctimeNsec) {
      return Future<PathIdentityStatus>.value(.sameInodeModified);
    }
    return Future<PathIdentityStatus>.value(.unchanged);
  });

  @override
  Future<void> acknowledgePathIdentity() => _ioMutex.synchronized(() {
    if (_closed) {
      throw StateError('IoStorageBackend ($path) is closed');
    }
    if (_hasCheckedStat &&
        _hasBaselineStat &&
        (!_baselineStat.hasInode ||
            !_checkedStat.hasInode ||
            (_checkedStat.dev == _baselineStat.dev &&
                _checkedStat.ino == _baselineStat.ino))) {
      _baselineStat.copyFrom(_checkedStat);
      _hasCheckedStat = false;
    }
    return Future<void>.value();
  });

  @override
  Stream<void>? watchPathEvents() {
    if (_closed || !FileSystemEntity.isWatchSupported) {
      return null;
    }
    return _PathEventWatcher(path).stream;
  }

  @override
  Future<void> reopen() => _ioMutex.synchronized(() async {
    if (_closed) {
      throw StateError('IoStorageBackend ($path) is closed');
    }
    _probePathStat();
    if (!_probeStat.exists) {
      _releaseOpenHandleSync();
      throw WalPackNotFoundException(path);
    }

    final oldRaf = _raf;
    _knownPos = -1;
    _closeDarwinSyncFd();
    final mode = readOnly ? FileMode.read : FileMode.append;
    try {
      if (ioMode != .async) {
        _raf = keepHandleOpen ? File(path).openSync(mode: mode) : null;
        if (!readOnly && keepHandleOpen) {
          _darwinSyncFd = PosixFs.openDarwinSyncFd(resolveReplaceTarget(path));
        }
        oldRaf?.closeSync();
      } else {
        _raf = keepHandleOpen ? await File(path).open(mode: mode) : null;
        if (!readOnly && keepHandleOpen) {
          _darwinSyncFd = PosixFs.openDarwinSyncFd(resolveReplaceTarget(path));
        }
        if (oldRaf != null) {
          await oldRaf.close();
        }
      }
    } on PathNotFoundException {
      _raf = null;
      try {
        oldRaf?.closeSync();
      } on Object {
        // Best-effort close.
      }
      throw WalPackNotFoundException(path);
    }
    _hasOpenedOnce = true;
    _allowInitialCreate = false;
    _captureBaselineStat();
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

/// Resolves [path] to its symlink target when [path] is a symlink (including
/// dangling symlinks whose target does not yet exist).
@internal
String resolveReplaceTarget(String path) {
  try {
    if (FileSystemEntity.isLinkSync(path)) {
      return canonicalizePath(path);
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

String _pathBasename(String filePath) {
  final slash = filePath.lastIndexOf('/');
  final backslash = Platform.isWindows ? filePath.lastIndexOf(r'\') : -1;
  final cut = slash > backslash ? slash : backslash;
  return cut < 0 ? filePath : filePath.substring(cut + 1);
}

bool _sameBasename(String a, String b) =>
    Platform.isWindows ? a.toLowerCase() == b.toLowerCase() : a == b;

final class _PathEventWatcher {
  _PathEventWatcher(this._path)
    : _pathDir = File(File(_path).absolute.path).parent.path,
      _pathName = _pathBasename(File(_path).absolute.path) {
    _hasAncestorSymlink = _detectAncestorSymlink(_path);
    _controller = StreamController<void>(
      onListen: _startWatching,
      onPause: _pause,
      onResume: _resume,
      onCancel: _cancel,
    );
  }

  static bool _detectAncestorSymlink(String path) {
    if (Platform.isWindows) {
      return false;
    }
    try {
      if (FileSystemEntity.isLinkSync(path)) {
        return false;
      }
      final normalizedAbs = Uri.file(File(path).absolute.path).toFilePath();
      return canonicalizePath(path) != normalizedAbs;
    } on Object {
      return false;
    }
  }

  final String _path;
  final String _pathDir;
  final String _pathName;
  late final bool _hasAncestorSymlink;
  late final StreamController<void> _controller;
  StreamSubscription<FileSystemEvent>? _primarySub;
  StreamSubscription<FileSystemEvent>? _targetSub;
  String? _watchedTargetDir;
  String? _watchedTargetName;
  var _paused = false;

  Stream<void> get stream => _controller.stream;

  bool _matchesName(FileSystemEvent event, String expectedName) {
    if (_sameBasename(_pathBasename(event.path), expectedName)) {
      return true;
    }
    if (event is FileSystemMoveEvent && event.destination != null) {
      return _sameBasename(_pathBasename(event.destination!), expectedName);
    }
    return false;
  }

  void _bindTargetWatcher() {
    String? nextDir;
    String? nextName;
    try {
      if (FileSystemEntity.isLinkSync(_path) || _hasAncestorSymlink) {
        final resolved = canonicalizePath(_path);
        final resolvedDir = File(resolved).parent.path;
        final resolvedName = _pathBasename(resolved);
        if (Directory(resolvedDir).existsSync() &&
            (resolvedDir != _pathDir ||
                !_sameBasename(resolvedName, _pathName))) {
          nextDir = resolvedDir;
          nextName = resolvedName;
        }
      }
    } on Object {
      nextDir = null;
      nextName = null;
    }

    if (nextDir == _watchedTargetDir && nextName == _watchedTargetName) {
      return;
    }
    if (_targetSub != null) {
      unawaited(_targetSub!.cancel());
      _targetSub = null;
    }
    _watchedTargetDir = nextDir;
    _watchedTargetName = nextName;
    if (nextDir == null || nextName == null) {
      return;
    }
    final expected = nextName;
    try {
      _targetSub = Directory(nextDir).watch().listen(
        (event) {
          if (!_controller.isClosed && _matchesName(event, expected)) {
            _controller.add(null);
          }
        },
        onError: (_) {
          // Fall back silently to periodic watch timer on OS watch error and
          // allow rebinding if the target directory reappears.
          _watchedTargetDir = null;
          _watchedTargetName = null;
        },
      );
      if (_paused) {
        _targetSub?.pause();
      }
    } on Object {
      _targetSub = null;
      _watchedTargetDir = null;
      _watchedTargetName = null;
    }
  }

  void _startWatching() {
    try {
      _primarySub = Directory(_pathDir).watch().listen(
        (event) {
          if (!_controller.isClosed && _matchesName(event, _pathName)) {
            _bindTargetWatcher();
            _controller.add(null);
          }
        },
        onError: (_) {
          // Fall back silently to periodic watch timer on OS watch error.
        },
      );
    } on Object {
      _primarySub = null;
    }
    _bindTargetWatcher();
  }

  void _pause() {
    _paused = true;
    _primarySub?.pause();
    _targetSub?.pause();
  }

  void _resume() {
    _paused = false;
    _primarySub?.resume();
    _targetSub?.resume();
  }

  Future<void> _cancel() async {
    if (_primarySub != null) {
      await _primarySub!.cancel();
      _primarySub = null;
    }
    if (_targetSub != null) {
      await _targetSub!.cancel();
      _targetSub = null;
    }
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}

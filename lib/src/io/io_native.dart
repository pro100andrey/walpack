import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../backend/async_mutex.dart';
import '../backend/storage_backend.dart';
import '../errors.dart';
import '../integrity/crc32c.dart';
import '../integrity/xxh32.dart';

const _smallSegmentThreshold = 4096;
const _stagingBufferLimit = 16384;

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

/// Creates the default [TempDirLockStrategy] for a file at [path].
LockStrategy defaultNativeLockStrategy(
  String path, {
  required bool readOnly,
}) => TempDirLockStrategy(path);

/// Native `dart:io` [StorageBackend] built on [RandomAccessFile].
///
/// Features:
/// - Coalesces small adjacent write segments to minimize syscalls while
///   writing large borrowed payloads (`> 4 KiB`) directly without copying.
/// - Performs Copy-on-Write [atomicReplace] using a sibling temp file,
///   explicit `flush()`, and OS `rename()`.
/// - Supports [reopen] after an external process compacts and replaces the
///   underlying inode.
final class IoStorageBackend implements StorageBackend {
  IoStorageBackend._(this.path, this._raf, {required this.readOnly});

  /// Opens [path] as an [IoStorageBackend].
  ///
  /// Throws [WalPackNotFoundException] when the file does not exist and
  /// [createIfMissing] is `false` (or when [readOnly] is `true`).
  static Future<IoStorageBackend> open(
    String path, {
    required bool createIfMissing,
    required bool readOnly,
  }) async {
    final file = File(path);
    final exists = file.existsSync();
    if (!exists && (!createIfMissing || readOnly)) {
      throw WalPackNotFoundException(path);
    }
    if (!exists && !file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }

    final raf = await file.open(
      mode: readOnly ? FileMode.read : FileMode.append,
    );
    return IoStorageBackend._(path, raf, readOnly: readOnly);
  }

  /// Filesystem path of the container file.
  final String path;

  /// Whether this backend was opened read-only.
  final bool readOnly;

  RandomAccessFile? _raf;
  var _closed = false;
  var _tempCounter = 0;

  RandomAccessFile _requireOpen() {
    final raf = _raf;
    if (_closed || raf == null) {
      throw StateError('IoStorageBackend ($path) is closed');
    }
    return raf;
  }

  @override
  Future<int> length() => _requireOpen().length();

  @override
  Future<Uint8List> readAt(int offset, int length) async {
    final raf = _requireOpen();
    if (offset < 0 || length < 0) {
      throw RangeError('Negative offset ($offset) or length ($length)');
    }
    if (length == 0) {
      return Uint8List(0);
    }

    await raf.setPosition(offset);
    final bytes = await raf.read(length);
    if (bytes.length != length) {
      throw RangeError(
        'Short read at offset $offset: requested $length, got ${bytes.length}',
      );
    }
    return bytes;
  }

  @override
  Future<void> writeSegmentsAt(int offset, List<Uint8List> segments) async {
    final raf = _requireOpen();
    if (readOnly) {
      throw const WalPackReadOnlyException();
    }
    if (offset < 0) {
      throw RangeError.value(offset, 'offset', 'Must be non-negative');
    }

    await raf.setPosition(offset);

    if (segments.isEmpty) {
      return;
    }
    if (segments.length == 1) {
      final only = segments.first;
      if (only.isNotEmpty) {
        await raf.writeFrom(only);
      }
      return;
    }

    // Coalesce small header/index segments into a single staging write while
    // writing large borrowed chunk/blob payloads directly without copying.
    Uint8List? staging;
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
        staging ??= Uint8List(_stagingBufferLimit);
        staging.setRange(stagedLen, stagedLen + seg.length, seg);
        stagedLen += seg.length;
      } else {
        await flushStaging();
        await raf.writeFrom(seg);
      }
    }

    await flushStaging();
  }

  @override
  Future<void> truncate(int newLength) async {
    final raf = _requireOpen();
    if (readOnly) {
      throw const WalPackReadOnlyException();
    }
    await raf.truncate(newLength);
  }

  @override
  Future<void> flush() async {
    final raf = _requireOpen();
    if (!readOnly) {
      await raf.flush();
    }
  }

  @override
  Future<void> atomicReplace(
    Future<void> Function(StorageBackend temp) buildTemp,
  ) async {
    final oldRaf = _requireOpen();
    if (readOnly) {
      throw const WalPackReadOnlyException();
    }

    final tempPath = '$path.compact.$pid.${_tempCounter++}.tmp';
    final tempFile = File(tempPath);
    if (tempFile.existsSync()) {
      tempFile.deleteSync();
    }

    final tempBackend = await IoStorageBackend.open(
      tempPath,
      createIfMissing: true,
      readOnly: false,
    );

    try {
      await buildTemp(tempBackend);
      await tempBackend.flush();
      await tempBackend.close();

      if (Platform.isWindows) {
        await oldRaf.close();
        _raf = null;
        await tempFile.rename(path);
        _raf = await File(path).open(mode: FileMode.append);
      } else {
        await tempFile.rename(path);
        _raf = await File(path).open(mode: FileMode.append);
        await oldRaf.close();
      }
    } on Object {
      try {
        if (!tempBackend._closed) {
          await tempBackend.close();
        }
      } on Object {
        // Ignore secondary cleanup error.
      }
      try {
        if (tempFile.existsSync()) {
          tempFile.deleteSync();
        }
      } on Object {
        // Ignore secondary cleanup error.
      }
      rethrow;
    }
  }

  @override
  Future<void> reopen() async {
    if (_closed) {
      throw StateError('IoStorageBackend ($path) is closed');
    }
    final oldRaf = _raf;
    final nextRaf = await File(
      path,
    ).open(mode: readOnly ? FileMode.read : FileMode.append);
    _raf = nextRaf;
    if (oldRaf != null) {
      await oldRaf.close();
    }
  }

  @override
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    final raf = _raf;
    _raf = null;
    if (raf != null) {
      await raf.close();
    }
  }
}

final class _SharedLockSlot {
  _SharedLockSlot(this.lockPath);

  final String lockPath;
  final mutex = AsyncMutex();
  RandomAccessFile? raf;
  var refCount = 0;

  Future<RandomAccessFile> ensureOpen() async {
    final existing = raf;
    if (existing != null) {
      return existing;
    }
    final file = File(lockPath);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    final opened = await file.open(mode: FileMode.append);
    raf = opened;
    return opened;
  }

  Future<bool> releaseRef() => mutex.synchronized(() async {
    refCount--;
    if (refCount <= 0) {
      refCount = 0;
      final existing = raf;
      raf = null;
      if (existing != null) {
        await existing.close();
      }
      return true;
    }
    return false;
  });
}

final Map<String, _SharedLockSlot> _processLockRegistry = {};

_SharedLockSlot _acquireLockSlot(String lockPath) {
  final existing = _processLockRegistry[lockPath];
  if (existing != null) {
    existing.refCount++;
    return existing;
  }
  final created = _SharedLockSlot(lockPath)..refCount = 1;
  _processLockRegistry[lockPath] = created;
  return created;
}

/// Base class for OS-level `FileLock` strategies that coordinate both across
/// separate OS processes (via `FileLock`) and across multiple handles within
/// the same Dart isolate (via an isolate-wide mutex per lock file).
abstract base class _FileLockStrategyBase implements LockStrategy {
  _FileLockStrategyBase(String lockPath)
    : _slot = _acquireLockSlot(lockPath),
      _lockPath = lockPath;

  final String _lockPath;
  final _SharedLockSlot _slot;
  var _closed = false;

  @override
  Future<T> withSharedLock<T>(Future<T> Function() action) =>
      _runWithMode(FileLock.blockingShared, action);

  @override
  Future<T> withExclusiveLock<T>(Future<T> Function() action) =>
      _runWithMode(FileLock.blockingExclusive, action);

  Future<T> _runWithMode<T>(
    FileLock mode,
    Future<T> Function() action,
  ) {
    if (_closed) {
      throw const WalPackLockException('LockStrategy has been closed');
    }
    return _slot.mutex.synchronized(() async {
      final RandomAccessFile raf;
      try {
        raf = await _slot.ensureOpen();
        await raf.lock(mode);
      } on Object catch (error) {
        throw WalPackLockException(
          'Failed to acquire file lock on $_lockPath',
          error,
        );
      }

      try {
        return await action();
      } finally {
        try {
          await raf.unlock();
        } on Object {
          // Best-effort unlock.
        }
      }
    });
  }

  @override
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    final empty = await _slot.releaseRef();
    if (empty && identical(_processLockRegistry[_lockPath], _slot)) {
      _processLockRegistry.remove(_lockPath);
    }
  }
}

/// Recommended multi-process [LockStrategy] that keeps the project directory
/// strictly single-file by placing a tiny zero-byte lock file inside the OS
/// runtime/temp directory (`XDG_RUNTIME_DIR` or `Directory.systemTemp`).
///
/// Storing the lock outside the target path also ensures the lock inode never
/// changes when `compact()` atomically `rename()`s the container file.
final class TempDirLockStrategy extends _FileLockStrategyBase {
  /// Creates a [TempDirLockStrategy] for the container at [targetPath].
  TempDirLockStrategy(String targetPath, {String? lockDirectory})
    : super(_resolveTempLockPath(targetPath, lockDirectory));

  static String _resolveTempLockPath(String targetPath, String? lockDirectory) {
    final canonical = _canonicalizePath(targetPath);
    final encoded = utf8.encode(canonical);
    final bytes = encoded;
    final h1 = xxh32(bytes).toRadixString(16).padLeft(8, '0');
    final h2 = crc32c(bytes).toRadixString(16).padLeft(8, '0');
    final dir =
        lockDirectory ??
        Platform.environment['XDG_RUNTIME_DIR'] ??
        Directory.systemTemp.path;
    return '$dir${Platform.pathSeparator}walpack_locks'
        '${Platform.pathSeparator}$h1$h2.lock';
  }

  static String _canonicalizePath(String targetPath) {
    final file = File(targetPath);
    final abs = file.absolute.path;
    final sep = Platform.pathSeparator;
    final idx = abs.lastIndexOf(sep);
    if (idx <= 0) {
      return abs;
    }
    final parentPath = abs.substring(0, idx);
    final name = abs.substring(idx + 1);
    final parent = Directory(parentPath);
    if (parent.existsSync()) {
      try {
        return '${parent.resolveSymbolicLinksSync()}$sep$name';
      } on Object {
        return abs;
      }
    }
    return abs;
  }
}

/// Multi-process [LockStrategy] storing `<targetPath>.lock` directly next to
/// the container file (useful on network/shared filesystems where all peers must
/// see the same lock file path regardless of temp directory location).
final class AdjacentLockStrategy extends _FileLockStrategyBase {
  /// Creates an [AdjacentLockStrategy] for the container at [targetPath].
  AdjacentLockStrategy(String targetPath) : super('$targetPath.lock');
}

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

/// Creates the default [TempDirLockStrategy] for a file at [path].
LockStrategy defaultNativeLockStrategy(
  String path, {
  required bool readOnly,
}) => TempDirLockStrategy(path);

/// Native `dart:io` [StorageBackend] built on [RandomAccessFile].
///
/// Features:
/// - Tracks the current file cursor (`_knownPos`) to skip redundant
///   `setPosition` syscalls during sequential WAL appends and compaction.
/// - Runs operations `<= 256 KiB` synchronously in [IoMode.hybrid] to
///   avoid Dart VM IO thread-pool roundtrips while delegating large transfers
///   and `flush()` cleanly.
/// - Coalesces small adjacent write segments (`<= 4 KiB`) into a single syscall
///   buffer while writing large borrowed payloads directly without copying.
/// - Streams chunks during compaction via a reusable 512 KiB buffer
///   ([copyRangeTo]).
/// - Performs Copy-on-Write [atomicReplace] using a sibling temp file,
///   explicit `flush()`, and OS `rename()`.
final class IoStorageBackend implements FastCopyStorageBackend {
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
  }) {
    final file = File(path);
    final exists = file.existsSync();
    if (!exists && (!createIfMissing || readOnly)) {
      throw WalPackNotFoundException(path);
    }
    if (!exists && !file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }

    final keepOpen = keepHandleOpen ?? !Platform.isWindows;
    return Future<IoStorageBackend>.value(
      IoStorageBackend._(
        path,
        null,
        readOnly: readOnly,
        ioMode: ioMode,
        keepHandleOpen: keepOpen,
      ),
    );
  }

  /// Filesystem path of the container file.
  final String path;

  /// Whether this backend was opened read-only.
  final bool readOnly;

  /// I/O mode controlling sync vs async execution thresholds.
  final IoMode ioMode;

  /// Whether the OS [RandomAccessFile] descriptor stays open between calls.
  final bool keepHandleOpen;

  RandomAccessFile? _raf;
  Uint8List? _stagingBuffer;
  var _closed = false;
  var _tempCounter = 0;
  var _knownPos = -1;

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
    _knownPos = -1;
    return opened;
  }

  void _releaseIfTransient() {
    if (!keepHandleOpen) {
      final raf = _raf;
      _raf = null;
      _knownPos = -1;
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
  Future<int> length() async {
    final raf = _requireOpen();
    try {
      if (ioMode != .async) {
        return raf.lengthSync();
      }
      return await raf.length();
    } finally {
      _releaseIfTransient();
    }
  }

  @override
  Future<Uint8List> readAt(int offset, int length) async {
    if (offset < 0 || length < 0) {
      throw RangeError('Negative offset ($offset) or length ($length)');
    }
    if (length == 0) {
      return Uint8List(0);
    }

    final raf = _requireOpen();
    try {
      if (_useSyncForSize(length)) {
        _seekSync(raf, offset);
        final bytes = raf.readSync(length);
        if (bytes.length != length) {
          _knownPos = -1;
          throw RangeError(
            'Short read at offset $offset: requested $length, '
            'got ${bytes.length}',
          );
        }
        _knownPos = offset + length;
        return bytes;
      }

      await _seekAsync(raf, offset);
      final bytes = await raf.read(length);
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
  }

  @override
  Future<void> writeSegmentsAt(int offset, List<Uint8List> segments) async {
    if (readOnly) {
      throw const WalPackReadOnlyException();
    }
    if (offset < 0) {
      throw RangeError.value(offset, 'offset', 'Must be non-negative');
    }
    if (segments.isEmpty) {
      return;
    }

    var totalBytes = 0;
    for (final seg in segments) {
      totalBytes += seg.length;
    }
    if (totalBytes == 0) {
      return;
    }

    final raf = _requireOpen();
    try {
      if (_useSyncForSize(totalBytes)) {
        _writeSegmentsSync(raf, offset, segments, totalBytes);
        return;
      }
      await _writeSegmentsAsync(raf, offset, segments, totalBytes);
    } on Object {
      _knownPos = -1;
      rethrow;
    } finally {
      _releaseIfTransient();
    }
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
    final raf = _requireOpen();
    final copyBufSize = length < _fastCopyBufferSize
        ? length
        : _fastCopyBufferSize;
    final buffer = Uint8List(copyBufSize);
    final useAsyncDest = dest is IoStorageBackend && dest.ioMode == .async;
    final useAsync = ioMode == .async || useAsyncDest;

    try {
      if (useAsync) {
        await _copyRangeAsync(
          raf: raf,
          buffer: buffer,
          sourceOffset: sourceOffset,
          length: length,
          dest: dest,
          destOffset: destOffset,
        );
      } else {
        await _copyRangeSync(
          raf: raf,
          buffer: buffer,
          sourceOffset: sourceOffset,
          length: length,
          dest: dest,
          destOffset: destOffset,
        );
      }
      _knownPos = sourceOffset + length;
    } on Object {
      _knownPos = -1;
      rethrow;
    } finally {
      _releaseIfTransient();
    }
  }

  Never _throwShortCopyRead(int offset, int expected, int actual) {
    _knownPos = -1;
    throw RangeError(
      'Short copy read at $offset: expected $expected, got $actual',
    );
  }

  Future<void> _copyRangeAsync({
    required RandomAccessFile raf,
    required Uint8List buffer,
    required int sourceOffset,
    required int length,
    required StorageBackend dest,
    required int destOffset,
  }) async {
    final bufSize = buffer.length;
    await _seekAsync(raf, sourceOffset);
    var copied = 0;

    if (dest is IoStorageBackend && !dest.readOnly) {
      final destRaf = dest._requireOpen();
      try {
        await dest._seekAsync(destRaf, destOffset);
        while (copied < length) {
          final rem = length - copied;
          final take = rem > bufSize ? bufSize : rem;
          final read = await raf.readInto(buffer, 0, take);
          if (read != take) {
            _throwShortCopyRead(sourceOffset + copied, take, read);
          }
          await destRaf.writeFrom(buffer, 0, read);
          copied += read;
        }
        dest._knownPos = destOffset + length;
        return;
      } on Object {
        dest._knownPos = -1;
        rethrow;
      } finally {
        dest._releaseIfTransient();
      }
    }

    while (copied < length) {
      final rem = length - copied;
      final take = rem > bufSize ? bufSize : rem;
      final read = await raf.readInto(buffer, 0, take);
      if (read != take) {
        _throwShortCopyRead(sourceOffset + copied, take, read);
      }
      await dest.writeSegmentsAt(
        destOffset + copied,
        [Uint8List.sublistView(buffer, 0, read)],
      );
      copied += read;
    }
  }

  Future<void> _copyRangeSync({
    required RandomAccessFile raf,
    required Uint8List buffer,
    required int sourceOffset,
    required int length,
    required StorageBackend dest,
    required int destOffset,
  }) async {
    final bufSize = buffer.length;
    _seekSync(raf, sourceOffset);
    var copied = 0;

    if (dest is IoStorageBackend && !dest.readOnly) {
      final destRaf = dest._requireOpen();
      try {
        dest._seekSync(destRaf, destOffset);
        while (copied < length) {
          final rem = length - copied;
          final take = rem > bufSize ? bufSize : rem;
          final read = raf.readIntoSync(buffer, 0, take);
          if (read != take) {
            _throwShortCopyRead(sourceOffset + copied, take, read);
          }
          destRaf.writeFromSync(buffer, 0, read);
          copied += read;
        }
        dest._knownPos = destOffset + length;
        return;
      } on Object {
        dest._knownPos = -1;
        rethrow;
      } finally {
        dest._releaseIfTransient();
      }
    }

    while (copied < length) {
      final rem = length - copied;
      final take = rem > bufSize ? bufSize : rem;
      final read = raf.readIntoSync(buffer, 0, take);
      if (read != take) {
        _throwShortCopyRead(sourceOffset + copied, take, read);
      }
      await dest.writeSegmentsAt(
        destOffset + copied,
        [Uint8List.sublistView(buffer, 0, read)],
      );
      copied += read;
    }
  }

  @override
  Future<void> truncate(int newLength) async {
    RangeError.checkNotNegative(newLength, 'newLength');
    if (readOnly) {
      throw const WalPackReadOnlyException();
    }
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
  }

  @override
  Future<void> flush() async {
    if (readOnly) {
      return;
    }
    final raf = _requireOpen();
    try {
      if (ioMode == .sync) {
        raf.flushSync();
      } else {
        await raf.flush();
      }
    } finally {
      _releaseIfTransient();
    }
  }

  @override
  Future<void> atomicReplace(
    Future<void> Function(StorageBackend temp) buildTemp,
  ) async {
    if (readOnly) {
      throw const WalPackReadOnlyException();
    }
    if (_closed) {
      throw StateError('IoStorageBackend ($path) is closed');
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
      ioMode: ioMode,
      keepHandleOpen: true,
    );

    try {
      await buildTemp(tempBackend);
      await tempBackend.flush();
      await tempBackend.close();

      final oldRaf = _raf;
      _knownPos = -1;
      if (Platform.isWindows || !keepHandleOpen) {
        _raf = null;
        if (oldRaf != null) {
          await oldRaf.close();
        }
        await tempFile.rename(path);
        if (keepHandleOpen) {
          _raf = await File(path).open(mode: FileMode.append);
        }
      } else {
        await tempFile.rename(path);
        _raf = null;
        if (oldRaf != null) {
          await oldRaf.close();
        }
        _raf = await File(path).open(mode: FileMode.append);
      }
    } on Object {
      _knownPos = -1;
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
    _knownPos = -1;
    final mode = readOnly ? FileMode.read : FileMode.append;
    if (ioMode != .async) {
      _raf = keepHandleOpen ? File(path).openSync(mode: mode) : null;
      oldRaf?.closeSync();
      return;
    }
    _raf = keepHandleOpen ? await File(path).open(mode: mode) : null;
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
    _knownPos = -1;
    final raf = _raf;
    _raf = null;
    if (raf != null) {
      if (ioMode != .async) {
        raf.closeSync();
      } else {
        await raf.close();
      }
    }
  }
}

final class _SharedLockSlot {
  _SharedLockSlot(this.lockPath);

  final String lockPath;
  final mutex = AsyncMutex();
  final genBuf = Uint8List(8);
  late final genView = ByteData.sublistView(genBuf);
  RandomAccessFile? raf;
  var refCount = 0;

  RandomAccessFile ensureOpenSync() {
    final existing = raf;
    if (existing != null) {
      return existing;
    }
    final file = File(lockPath);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    final opened = file.openSync(mode: FileMode.append);
    raf = opened;
    return opened;
  }

  Future<void> releaseRef(void Function() onEmpty) => mutex.synchronized(() {
    refCount--;
    if (refCount <= 0) {
      refCount = 0;
      final existing = raf;
      raf = null;
      existing?.closeSync();
      onEmpty();
    }
    return Future<void>.value();
  });
}

final _processLockRegistry = <String, _SharedLockSlot>{};

enum _LockHoldMode { none, shared, exclusive }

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
/// separate OS processes (via non-blocking `lockSync` fast path + blocking
/// `FileLock` fallback) and across multiple handles within the same Dart
/// isolate (via an isolate-wide mutex per lock file).
///
/// Also persists the 8-byte compaction generation inside the lock file so
/// cooperating handles detect external compactions without reopening data
/// descriptors unnecessarily.
abstract base class _FileLockStrategyBase
    implements GenerationAwareLockStrategy {
  _FileLockStrategyBase(String lockPath)
    : _slot = _acquireLockSlot(lockPath),
      _lockPath = lockPath;

  final String _lockPath;
  final _SharedLockSlot _slot;
  var _closed = false;
  _LockHoldMode _holdMode = .none;

  @override
  Future<T> withSharedLock<T>(Future<T> Function() action) =>
      _runWithMode(.shared, .blockingShared, .shared, action);

  @override
  Future<T> withExclusiveLock<T>(Future<T> Function() action) =>
      _runWithMode(.exclusive, .blockingExclusive, .exclusive, action);

  @override
  int readGenerationSync() {
    if (_holdMode == .none) {
      throw const WalPackLockException(
        'readGenerationSync must be called while holding lock',
      );
    }
    final raf = _slot.raf;
    if (raf == null) {
      return 0;
    }
    raf.setPositionSync(0);
    final read = raf.readIntoSync(_slot.genBuf);
    if (read < 8) {
      return 0;
    }
    final lo = _slot.genView.getUint32(0, .little);
    final hi = _slot.genView.getUint32(4, .little);
    return lo + hi * 4294967296;
  }

  @override
  void writeGenerationSync(int generation) {
    RangeError.checkNotNegative(generation, 'generation');
    if (_holdMode != .exclusive) {
      throw const WalPackLockException(
        'writeGenerationSync must be called while holding an exclusive lock',
      );
    }
    final raf = _slot.raf;
    if (raf == null) {
      return;
    }
    final lo = generation % 4294967296;
    final hi = (generation - lo) ~/ 4294967296;
    _slot.genView
      ..setUint32(0, lo, .little)
      ..setUint32(4, hi, .little);
    raf
      ..setPositionSync(0)
      ..writeFromSync(_slot.genBuf);
  }

  Future<T> _runWithMode<T>(
    FileLock nonBlockingMode,
    FileLock blockingMode,
    _LockHoldMode holdMode,
    Future<T> Function() action,
  ) {
    if (_closed) {
      throw const WalPackLockException('LockStrategy has been closed');
    }
    return _slot.mutex.synchronized(() async {
      final RandomAccessFile raf;
      try {
        raf = _slot.ensureOpenSync();
        try {
          raf.lockSync(nonBlockingMode);
        } on FileSystemException {
          await raf.lock(blockingMode);
        }
      } on Object catch (error) {
        throw WalPackLockException(
          'Failed to acquire file lock on $_lockPath',
          error,
        );
      }

      _holdMode = holdMode;
      try {
        return await action();
      } finally {
        _holdMode = .none;
        try {
          raf.unlockSync();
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
    await _slot.releaseRef(() {
      if (identical(_processLockRegistry[_lockPath], _slot)) {
        _processLockRegistry.remove(_lockPath);
      }
    });
  }
}

String _canonicalizePath(String targetPath) {
  final normalized = Platform.isWindows
      ? targetPath.replaceAll('/', r'\')
      : targetPath;
  final file = File(normalized);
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

/// Recommended multi-process [LockStrategy] that keeps the project directory
/// strictly single-file by placing a tiny lock file inside the OS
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
    final bytes = utf8.encode(canonical);
    final h1 = xxh32(bytes).toRadixString(16).padLeft(8, '0');
    final h2 = crc32c(bytes).toRadixString(16).padLeft(8, '0');
    final dir =
        lockDirectory ??
        Platform.environment['XDG_RUNTIME_DIR'] ??
        Directory.systemTemp.path;
    return '$dir${Platform.pathSeparator}walpack_locks'
        '${Platform.pathSeparator}$h1$h2.lock';
  }
}

/// Multi-process [LockStrategy] storing `<targetPath>.lock` directly next to
/// the container file (useful on network/shared filesystems where all peers must
/// see the same lock file path regardless of temp directory location).
final class AdjacentLockStrategy extends _FileLockStrategyBase {
  /// Creates an [AdjacentLockStrategy] for the container at [targetPath].
  AdjacentLockStrategy(String targetPath)
    : super('${_canonicalizePath(targetPath)}.lock');
}

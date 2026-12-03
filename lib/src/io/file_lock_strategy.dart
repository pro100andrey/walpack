import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../backend/async_mutex.dart';
import '../backend/storage_backend.dart';
import '../errors.dart';
import '../integrity/crc32c.dart';
import '../integrity/xxh32.dart';

/// Creates the default [AdjacentLockStrategy] for a file at [path].
///
/// The lock file location is derived only from the container path, so every
/// process opening the same container coordinates through the same lock no
/// matter its environment (`TMPDIR`, `XDG_RUNTIME_DIR`, user, sandbox).
LockStrategy defaultNativeLockStrategy(
  String path, {
  required bool readOnly,
  Duration? timeout,
}) => AdjacentLockStrategy(path, readOnly: readOnly, timeout: timeout);

/// Returns `true` if [error] indicates lock contention (another process holds
/// the OS lock) rather than a permanent filesystem failure (e.g. `ENOLCK`,
/// `EBADF`, `EOPNOTSUPP`, or NFS errors).
@internal
bool isLockContentionError(FileSystemException error) {
  final code = error.osError?.errorCode;
  if (code == null) {
    return false;
  }
  if (Platform.isWindows) {
    // ERROR_SHARING_VIOLATION (32) / ERROR_LOCK_VIOLATION (33).
    return code == 33 || code == 32;
  }
  if (Platform.isMacOS || Platform.isIOS) {
    // EACCES (13) / EAGAIN (35).
    return code == 35 || code == 13;
  }
  // Linux / Android / POSIX: EAGAIN / EWOULDBLOCK (11) or EACCES (13).
  return code == 11 || code == 13;
}

final class _SharedLockSlot {
  _SharedLockSlot(this.lockPath, {required this.readOnly});

  final String lockPath;

  /// Whether every handle sharing this slot is read-only (opens the lock file
  /// without write access when it already exists).
  bool readOnly;
  final mutex = AsyncMutex();

  /// 16-byte two-phase generation state:
  /// `[committedGen: u64 LE, pendingGen: u64 LE]`.
  final genBuf = Uint8List(16);
  late final genView = ByteData.sublistView(genBuf);
  RandomAccessFile? raf;
  var _rafWritable = false;
  var refCount = 0;

  /// Opens (or returns) the lock descriptor. Must run inside [mutex] so no
  /// lock is held while an upgrade closes a read-only descriptor (closing any
  /// descriptor drops every POSIX record lock this process holds on it).
  RandomAccessFile ensureOpenSync() {
    final existing = raf;
    if (existing != null) {
      if (_rafWritable || readOnly) {
        return existing;
      }
      raf = null;
      existing.closeSync();
    }
    final file = File(lockPath);
    if (readOnly && file.existsSync()) {
      // A shared lock only needs read access, so read-only peers work in
      // directories they cannot write to.
      final opened = file.openSync();
      raf = opened;
      _rafWritable = false;
      return opened;
    }
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    final opened = file.openSync(mode: FileMode.append);
    raf = opened;
    _rafWritable = true;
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

_SharedLockSlot _acquireLockSlot(String lockPath, {required bool readOnly}) {
  final existing = _processLockRegistry[lockPath];
  if (existing != null) {
    existing.refCount++;
    if (!readOnly) {
      // A writable handle joined: the descriptor is upgraded on next use.
      existing.readOnly = false;
    }
    return existing;
  }
  final created = _SharedLockSlot(lockPath, readOnly: readOnly)..refCount = 1;
  _processLockRegistry[lockPath] = created;
  return created;
}

/// Base class for OS-level `FileLock` strategies that coordinate both across
/// separate OS processes (via non-blocking `lockSync` fast path + blocking
/// `FileLock` fallback) and across multiple handles within the same Dart
/// isolate (via an isolate-wide mutex per lock file).
///
/// Persists a 16-byte two-phase compaction generation pair
/// `[committedGen, pendingGen]` inside the lock file so cooperating handles
/// detect external compactions without reopening data descriptors
/// unnecessarily, and still recover safely if a process crashes between
/// `rename()` and updating the committed generation.
abstract base class _FileLockStrategyBase
    implements TwoPhaseGenerationLockStrategy {
  _FileLockStrategyBase(
    String lockPath, {
    required bool readOnly,
    Duration? timeout,
  }) : _timeout = _checkTimeout(timeout),
       _slot = _acquireLockSlot(lockPath, readOnly: readOnly),
       _lockPath = lockPath;

  static Duration? _checkTimeout(Duration? timeout) {
    if (timeout != null && timeout.isNegative) {
      throw ArgumentError.value(timeout, 'timeout', 'Must not be negative');
    }
    return timeout;
  }

  final String _lockPath;

  /// Maximum time to wait for a contended OS lock (`null` waits forever).
  final Duration? _timeout;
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
  int readGenerationSync() => readGenerationStateSync().committed;

  @override
  ({int committed, int pending}) readGenerationStateSync() {
    if (_holdMode == .none) {
      throw const WalPackLockException(
        'readGenerationStateSync must be called while holding lock',
      );
    }
    final raf = _slot.raf;
    if (raf == null) {
      return (committed: 0, pending: 0);
    }
    raf.setPositionSync(0);
    final read = raf.readIntoSync(_slot.genBuf);
    if (read < 8) {
      return (committed: 0, pending: 0);
    }
    final cLo = _slot.genView.getUint32(0, .little);
    final cHi = _slot.genView.getUint32(4, .little);
    final committed = cLo + cHi * 4294967296;
    if (read < 16) {
      return (committed: committed, pending: committed);
    }
    final pLo = _slot.genView.getUint32(8, .little);
    final pHi = _slot.genView.getUint32(12, .little);
    final pending = pLo + pHi * 4294967296;
    return (committed: committed, pending: pending);
  }

  @override
  void writeGenerationSync(int generation) =>
      writeGenerationStateSync(committed: generation, pending: generation);

  @override
  void writeGenerationStateSync({
    required int committed,
    required int pending,
  }) {
    RangeError.checkNotNegative(committed, 'committed');
    RangeError.checkNotNegative(pending, 'pending');
    if (_holdMode != .exclusive) {
      throw const WalPackLockException(
        'writeGenerationStateSync must be called while holding an exclusive '
        'lock',
      );
    }
    final raf = _slot.raf;
    if (raf == null) {
      return;
    }
    final cLo = committed % 4294967296;
    final cHi = (committed - cLo) ~/ 4294967296;
    final pLo = pending % 4294967296;
    final pHi = (pending - pLo) ~/ 4294967296;
    _slot.genView
      ..setUint32(0, cLo, .little)
      ..setUint32(4, cHi, .little)
      ..setUint32(8, pLo, .little)
      ..setUint32(12, pHi, .little);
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
      return Future<T>.error(
        const WalPackLockException('LockStrategy has been closed'),
      );
    }
    return _slot.mutex.synchronized(() async {
      final RandomAccessFile raf;
      try {
        raf = _slot.ensureOpenSync();
      } on FileSystemException catch (error) {
        if (holdMode == .shared &&
            _slot.readOnly &&
            !File(_lockPath).existsSync()) {
          // Read-only access where the lock file cannot be created (e.g. a
          // read-only directory): no peer with the same permissions can
          // create it either, so proceed unlocked. Readers never truncate
          // or write, so a concurrent torn append is simply ignored.
          _holdMode = holdMode;
          try {
            return await action();
          } finally {
            _holdMode = .none;
          }
        }
        throw WalPackLockException(
          'Failed to open lock file $_lockPath',
          error,
        );
      }
      try {
        try {
          raf.lockSync(nonBlockingMode);
        } on FileSystemException catch (error) {
          if (!isLockContentionError(error)) {
            throw WalPackLockException(
              'Failed to acquire file lock on $_lockPath',
              error,
            );
          }
          final timeout = _timeout;
          if (timeout == null) {
            await raf.lock(blockingMode);
          } else {
            await _lockWithTimeout(raf, nonBlockingMode, timeout);
          }
        }
      } on WalPackLockException {
        rethrow;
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

  Future<void> _lockWithTimeout(
    RandomAccessFile raf,
    FileLock mode,
    Duration timeout,
  ) async {
    // Monotonic clock: wall-clock jumps (NTP) must not stretch the wait.
    final elapsed = Stopwatch()..start();
    var delay = const Duration(milliseconds: 1);
    while (true) {
      final remaining = timeout - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        throw WalPackLockException(
          'Timed out after ${timeout.inMilliseconds} ms waiting for lock '
          '$_lockPath (another process holds it)',
        );
      }
      await Future<void>.delayed(delay < remaining ? delay : remaining);
      try {
        raf.lockSync(mode);
        return;
      } on FileSystemException catch (error) {
        if (!isLockContentionError(error)) {
          throw WalPackLockException(
            'Failed to acquire file lock on $_lockPath',
            error,
          );
        }
        if (delay < const Duration(milliseconds: 50)) {
          delay *= 2;
        }
      }
    }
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

/// Canonicalizes [targetPath] by resolving symlinks (including dangling
/// symlinks whose target does not yet exist, or the parent directory when
/// [targetPath] does not yet exist).
@internal
String canonicalizePath(String targetPath, {int depth = 0}) {
  final normalized = Platform.isWindows
      ? targetPath.replaceAll('/', r'\')
      : targetPath;
  final file = File(normalized);
  final abs = file.absolute.path;
  if (file.existsSync()) {
    // Resolves symlinks to the file itself (and, on Windows, its true case).
    try {
      return file.resolveSymbolicLinksSync();
    } on Object {
      // Fall through to link/parent resolution.
    }
  }
  // Handle dangling symlinks so a not-yet-created container resolves to the
  // same lock path before and after creation.
  if (depth < 16 && FileSystemEntity.isLinkSync(abs)) {
    try {
      final rawTarget = Link(abs).targetSync();
      final isAbsolute = Platform.isWindows
          ? (rawTarget.length >= 2 && rawTarget[1] == ':') ||
                rawTarget.startsWith(r'\\') ||
                rawTarget.startsWith('/')
          : rawTarget.startsWith('/');
      final sep = Platform.pathSeparator;
      final resolved = isAbsolute
          ? rawTarget
          : '${File(abs).parent.path}$sep$rawTarget';
      return canonicalizePath(resolved, depth: depth + 1);
    } on Object {
      // Fall through to parent-only resolution.
    }
  }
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

/// Multi-process [LockStrategy] that keeps the container directory strictly
/// single-file by placing a tiny lock file in `lockDirectory` (default:
/// `Directory.systemTemp`).
///
/// **Every process opening the container must resolve the same lock
/// directory**: processes with different `TMPDIR` values (for example a GUI
/// session versus a cron job, a container, or another user) would lock
/// different files and lose mutual exclusion. Pass an explicit
/// `lockDirectory` shared by all peers, or use the default
/// [AdjacentLockStrategy], whose location depends only on the container path.
final class TempDirLockStrategy extends _FileLockStrategyBase {
  /// Creates a [TempDirLockStrategy] for the container at [targetPath].
  TempDirLockStrategy(
    String targetPath, {
    String? lockDirectory,
    super.readOnly = false,
    super.timeout,
  }) : super(_resolveTempLockPath(targetPath, lockDirectory));

  static String _resolveTempLockPath(String targetPath, String? lockDirectory) {
    final canonical = canonicalizePath(targetPath);
    final bytes = utf8.encode(canonical);
    final h1 = xxh32(bytes).toRadixString(16).padLeft(8, '0');
    final h2 = crc32c(bytes).toRadixString(16).padLeft(8, '0');
    final dir = lockDirectory ?? Directory.systemTemp.path;
    return '$dir${Platform.pathSeparator}walpack_locks'
        '${Platform.pathSeparator}$h1$h2.lock';
  }
}

/// Default multi-process [LockStrategy] storing `<targetPath>.lock` directly
/// next to the container file.
///
/// The lock location depends only on the (symlink-resolved) container path,
/// so all peers coordinate correctly regardless of environment variables,
/// users, or temp directories. The lock file's inode never changes when
/// `compact()` atomically `rename()`s the container.
final class AdjacentLockStrategy extends _FileLockStrategyBase {
  /// Creates an [AdjacentLockStrategy] for the container at [targetPath].
  ///
  /// With [readOnly], an existing lock file is opened without write access.
  ///
  /// With [timeout], a contended lock is retried with backoff and fails with
  /// `WalPackLockException` instead of waiting forever.
  AdjacentLockStrategy(
    String targetPath, {
    super.readOnly = false,
    super.timeout,
  }) : super('${canonicalizePath(targetPath)}.lock');
}

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../backend/async_mutex.dart';
import '../backend/storage_backend.dart';
import '../errors.dart';
import '../integrity/crc32c.dart';
import '../integrity/walpack_id.dart';
import '../integrity/xxh32.dart';
import 'posix_fs.dart';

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

  /// 32-byte two-phase generation & snapshot identity state:
  /// `[committedGen: u64 LE, pendingGen: u64 LE, containerId: (u32, u32) LE,
  /// snapshotId: (u32, u32) LE]`.
  final genBuf = Uint8List(32);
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
/// Persists a strict 32-byte two-phase compaction generation and snapshot
/// identity tuple `[committedGen, pendingGen, containerId, snapshotId]` inside
/// the lock file so cooperating handles detect external compactions and
/// recreations without reopening data descriptors unnecessarily, and still
/// recover safely if a process crashes between `rename()` and updating the
/// committed state.
abstract base class _FileLockStrategyBase
    implements SnapshotIdentityLockStrategy {
  _FileLockStrategyBase(
    String targetPath,
    String Function(String canonicalTarget) lockPathBuilder, {
    required bool readOnly,
    Duration? timeout,
  }) : _targetPath = targetPath,
       _absTargetPath = _normalizeAbsolutePath(targetPath),
       _absTargetUtf8Nul = _encodeNul(_normalizeAbsolutePath(targetPath)),
       _lockPathBuilder = lockPathBuilder,
       _readOnly = readOnly,
       _timeout = _checkTimeout(timeout) {
    final initialCanonical = canonicalizePath(targetPath);
    final initialLockPath = lockPathBuilder(initialCanonical);
    PosixFs.statPath(
      _absTargetPath,
      _probeStat,
      utf8PathNul: _absTargetUtf8Nul,
      followLinks: false,
    );
    _wasDirectSymlink = _probeStat.isSymlink;
    _hasAncestorSymlink =
        !Platform.isWindows &&
        !_wasDirectSymlink &&
        initialCanonical != _absTargetPath;
    if (_hasAncestorSymlink) {
      PosixFs.statPath(
        _absTargetPath,
        _probeStat,
        utf8PathNul: _absTargetUtf8Nul,
      );
      _lastTargetExists = _probeStat.exists;
      _lastTargetHasInode = _probeStat.hasInode;
      _lastTargetDev = _probeStat.dev;
      _lastTargetIno = _probeStat.ino;
    }
    _lockPath = initialLockPath;
    _slot = _acquireLockSlot(initialLockPath, readOnly: readOnly);
  }

  static String _normalizeAbsolutePath(String targetPath) {
    if (Platform.isWindows) {
      return File(targetPath.replaceAll('/', r'\')).absolute.path;
    }
    return Uri.file(File(targetPath).absolute.path).toFilePath();
  }

  static Uint8List _encodeNul(String path) {
    final encoded = utf8.encode(path);
    return Uint8List(encoded.length + 1)..setRange(0, encoded.length, encoded);
  }

  static Duration? _checkTimeout(Duration? timeout) {
    if (timeout != null && timeout.isNegative) {
      throw ArgumentError.value(timeout, 'timeout', 'Must not be negative');
    }
    return timeout;
  }

  final String _targetPath;
  final String _absTargetPath;
  final Uint8List _absTargetUtf8Nul;
  final String Function(String canonicalTarget) _lockPathBuilder;
  final bool _readOnly;

  /// Maximum time to wait for a contended OS lock (`null` waits forever).
  final Duration? _timeout;
  final _probeStat = PathStatSnapshot();
  var _wasDirectSymlink = false;
  var _hasAncestorSymlink = false;
  var _lastTargetExists = false;
  var _lastTargetHasInode = false;
  var _lastTargetDev = 0;
  var _lastTargetIno = 0;
  late String _lockPath;
  late _SharedLockSlot _slot;
  _SharedLockSlot? _heldSlot;
  var _closed = false;
  _LockHoldMode _holdMode = .none;

  String? _recheckLockPathIfSymlinkChanged() {
    PosixFs.statPath(
      _absTargetPath,
      _probeStat,
      utf8PathNul: _absTargetUtf8Nul,
      followLinks: false,
    );
    final isLinkNow = _probeStat.isSymlink;
    if (!_wasDirectSymlink && !isLinkNow && !_hasAncestorSymlink) {
      return null;
    }
    if (!_wasDirectSymlink && !isLinkNow && _hasAncestorSymlink) {
      PosixFs.statPath(
        _absTargetPath,
        _probeStat,
        utf8PathNul: _absTargetUtf8Nul,
      );
      if (_probeStat.exists == _lastTargetExists &&
          (!_probeStat.exists ||
              (_probeStat.hasInode &&
                  _lastTargetHasInode &&
                  _probeStat.dev == _lastTargetDev &&
                  _probeStat.ino == _lastTargetIno))) {
        return null;
      }
      _lastTargetExists = _probeStat.exists;
      _lastTargetHasInode = _probeStat.hasInode;
      _lastTargetDev = _probeStat.dev;
      _lastTargetIno = _probeStat.ino;
    }
    _wasDirectSymlink = isLinkNow;
    final canonical = canonicalizePath(_targetPath);
    if (!Platform.isWindows && !isLinkNow) {
      _hasAncestorSymlink = canonical != _absTargetPath;
    }
    final nextLockPath = _lockPathBuilder(canonical);
    return nextLockPath == _lockPath ? null : nextLockPath;
  }

  Future<void> _switchToLockPath(String nextLockPath) async {
    if (_closed || nextLockPath == _lockPath) {
      return;
    }
    final oldSlot = _slot;
    final oldLockPath = _lockPath;
    final nextSlot = _acquireLockSlot(nextLockPath, readOnly: _readOnly);
    _slot = nextSlot;
    _lockPath = nextLockPath;
    await oldSlot.releaseRef(() {
      if (identical(_processLockRegistry[oldLockPath], oldSlot)) {
        _processLockRegistry.remove(oldLockPath);
      }
    });
  }

  @override
  Future<T> withSharedLock<T>(Future<T> Function() action) =>
      _runWithMode(.shared, .blockingShared, .shared, action);

  @override
  Future<T> withExclusiveLock<T>(Future<T> Function() action) =>
      _runWithMode(.exclusive, .blockingExclusive, .exclusive, action);

  @override
  LockSnapshotState readSnapshotStateSync() {
    if (_holdMode == .none) {
      throw const WalPackLockException(
        'readSnapshotStateSync must be called while holding lock',
      );
    }
    final slot = _heldSlot ?? _slot;
    final raf = slot.raf;
    if (raf == null) {
      return (
        committed: 0,
        pending: 0,
        containerId: WalPackId.zero,
        snapshotId: WalPackId.zero,
      );
    }
    raf.setPositionSync(0);
    final read = raf.readIntoSync(slot.genBuf);
    if (read < 32) {
      return (
        committed: 0,
        pending: 0,
        containerId: WalPackId.zero,
        snapshotId: WalPackId.zero,
      );
    }
    final cLo = slot.genView.getUint32(0, .little);
    final cHi = slot.genView.getUint32(4, .little);
    final committed = cLo + cHi * 4294967296;
    final pLo = slot.genView.getUint32(8, .little);
    final pHi = slot.genView.getUint32(12, .little);
    final pending = pLo + pHi * 4294967296;
    final cidLo = slot.genView.getUint32(16, .little);
    final cidHi = slot.genView.getUint32(20, .little);
    final sidLo = slot.genView.getUint32(24, .little);
    final sidHi = slot.genView.getUint32(28, .little);
    return (
      committed: committed,
      pending: pending,
      containerId: WalPackId(cidLo, cidHi),
      snapshotId: WalPackId(sidLo, sidHi),
    );
  }

  @override
  void writeSnapshotStateSync({
    required int committed,
    required int pending,
    required WalPackId containerId,
    required WalPackId snapshotId,
  }) {
    RangeError.checkNotNegative(committed, 'committed');
    RangeError.checkNotNegative(pending, 'pending');
    if (_holdMode != .exclusive) {
      throw const WalPackLockException(
        'writeSnapshotStateSync must be called while holding an exclusive lock',
      );
    }
    final slot = _heldSlot ?? _slot;
    final raf = slot.raf;
    if (raf == null) {
      return;
    }
    final cLo = committed % 4294967296;
    final cHi = (committed - cLo) ~/ 4294967296;
    final pLo = pending % 4294967296;
    final pHi = (pending - pLo) ~/ 4294967296;
    slot.genView
      ..setUint32(0, cLo, .little)
      ..setUint32(4, cHi, .little)
      ..setUint32(8, pLo, .little)
      ..setUint32(12, pHi, .little)
      ..setUint32(16, containerId.lo, .little)
      ..setUint32(20, containerId.hi, .little)
      ..setUint32(24, snapshotId.lo, .little)
      ..setUint32(28, snapshotId.hi, .little);
    raf
      ..setPositionSync(0)
      ..writeFromSync(slot.genBuf);
  }

  Future<T> _runWithMode<T>(
    FileLock nonBlockingMode,
    FileLock blockingMode,
    _LockHoldMode holdMode,
    Future<T> Function() action,
  ) async {
    while (true) {
      if (_closed) {
        throw const WalPackLockException('LockStrategy has been closed');
      }
      final nextPath = _recheckLockPathIfSymlinkChanged();
      if (nextPath != null) {
        await _switchToLockPath(nextPath);
        if (_closed) {
          throw const WalPackLockException('LockStrategy has been closed');
        }
      }
      final slot = _slot;
      final lockPath = _lockPath;
      String? retryWithPath;
      late T result;
      await slot.mutex.synchronized(() async {
        if (_closed) {
          throw const WalPackLockException('LockStrategy has been closed');
        }
        // If another call or symlink retarget changed the target path while we
        // waited on this mutex, release and retry on the new slot.
        final rechecked = _recheckLockPathIfSymlinkChanged();
        if (rechecked != null) {
          retryWithPath = rechecked;
          return;
        }
        if (!identical(slot, _slot)) {
          retryWithPath = _lockPath;
          return;
        }

        final RandomAccessFile raf;
        try {
          raf = slot.ensureOpenSync();
        } on FileSystemException catch (error) {
          if (holdMode == .shared &&
              slot.readOnly &&
              !File(lockPath).existsSync()) {
            // Read-only access where the lock file cannot be created (e.g. a
            // read-only directory): no peer with the same permissions can
            // create it either, so proceed unlocked. Readers never truncate
            // or write, so a concurrent torn append is simply ignored.
            _heldSlot = slot;
            _holdMode = holdMode;
            try {
              result = await action();
              return;
            } finally {
              _holdMode = .none;
              _heldSlot = null;
            }
          }
          throw WalPackLockException(
            'Failed to open lock file $lockPath',
            error,
          );
        }
        try {
          try {
            raf.lockSync(nonBlockingMode);
          } on FileSystemException catch (error) {
            if (!isLockContentionError(error)) {
              throw WalPackLockException(
                'Failed to acquire file lock on $lockPath',
                error,
              );
            }
            final timeout = _timeout;
            if (timeout == null) {
              await raf.lock(blockingMode);
            } else {
              await _lockWithTimeout(raf, nonBlockingMode, timeout, lockPath);
            }
          }
        } on WalPackLockException {
          rethrow;
        } on Object catch (error) {
          throw WalPackLockException(
            'Failed to acquire file lock on $lockPath',
            error,
          );
        }

        _heldSlot = slot;
        _holdMode = holdMode;
        try {
          result = await action();
        } finally {
          _holdMode = .none;
          _heldSlot = null;
          try {
            raf.unlockSync();
          } on Object {
            // Best-effort unlock.
          }
        }
      });
      if (retryWithPath != null) {
        await _switchToLockPath(retryWithPath!);
        continue;
      }
      return result;
    }
  }

  Future<void> _lockWithTimeout(
    RandomAccessFile raf,
    FileLock mode,
    Duration timeout,
    String lockPath,
  ) async {
    // Monotonic clock: wall-clock jumps (NTP) must not stretch the wait.
    final elapsed = Stopwatch()..start();
    var delay = const Duration(milliseconds: 1);
    while (true) {
      final remaining = timeout - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        throw WalPackLockException(
          'Timed out after ${timeout.inMilliseconds} ms waiting for lock '
          '$lockPath (another process holds it)',
        );
      }
      await Future<void>.delayed(delay < remaining ? delay : remaining);
      try {
        raf.lockSync(mode);
        return;
      } on FileSystemException catch (error) {
        if (!isLockContentionError(error)) {
          throw WalPackLockException(
            'Failed to acquire file lock on $lockPath',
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
    final slot = _slot;
    final lockPath = _lockPath;
    await slot.releaseRef(() {
      if (identical(_processLockRegistry[lockPath], slot)) {
        _processLockRegistry.remove(lockPath);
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
  }) : super(
         targetPath,
         (canonical) => _tempLockPathForCanonical(canonical, lockDirectory),
       );

  static String _tempLockPathForCanonical(
    String canonical,
    String? lockDirectory,
  ) {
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
  }) : super(targetPath, (canonical) => '$canonical.lock');
}

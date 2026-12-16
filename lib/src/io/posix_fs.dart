import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:meta/meta.dart';

typedef _OpenDart = int Function(Pointer<Uint8> path, int flags, int mode);
typedef _PathIntDart = int Function(Pointer<Uint8> path, int value);
typedef _FdNative = Int32 Function(Int32 fd);
typedef _FdDart = int Function(int fd);
typedef _KillDart = int Function(int pid, int sig);
typedef _ErrnoLocDart = Pointer<Int32> Function();
typedef _FcntlDart = int Function(int fd, int cmd, int arg);
typedef _MallocDart = Pointer<Void> Function(int size);
typedef _FreeDart = void Function(Pointer<Void> ptr);
typedef _StatxDart =
    int Function(
      int dirfd,
      Pointer<Uint8> path,
      int flags,
      int mask,
      Pointer<Uint8> buf,
    );
typedef _DarwinStatDart = int Function(Pointer<Uint8> path, Pointer<Uint8> buf);

/// Reusable container for path metadata filled by [PosixFs.statPath] without
/// allocating per call.
@internal
final class PathStatSnapshot {
  /// Whether the target file currently exists.
  var exists = false;

  /// Whether the inspected path itself is a symbolic link (meaningful when
  /// queried with `followLinks: false`).
  var isSymlink = false;

  /// Whether [dev] and [ino] carry real POSIX device/inode identifiers.
  var hasInode = false;

  /// Device identifier (`(major << 32) | minor` on Linux `statx`, `st_dev` on
  /// Darwin, `0` on fallback).
  var dev = 0;

  /// Inode number (`0` on fallback).
  var ino = 0;

  /// File byte size.
  var size = 0;

  /// Modification time seconds (or microseconds since epoch on fallback).
  var mtimeSec = 0;

  /// Modification time nanoseconds (`0` on fallback).
  var mtimeNsec = 0;

  /// Status-change time seconds (or microseconds since epoch on fallback).
  var ctimeSec = 0;

  /// Status-change time nanoseconds (`0` on fallback).
  var ctimeNsec = 0;

  /// Copies all fields from [other].
  void copyFrom(PathStatSnapshot other) {
    exists = other.exists;
    isSymlink = other.isSymlink;
    hasInode = other.hasInode;
    dev = other.dev;
    ino = other.ino;
    size = other.size;
    mtimeSec = other.mtimeSec;
    mtimeNsec = other.mtimeNsec;
    ctimeSec = other.ctimeSec;
    ctimeNsec = other.ctimeNsec;
  }
}

/// Minimal libc bindings for durability, permission, and process-liveness
/// operations `dart:io` lacks: `fsync()` / Darwin `F_FULLFSYNC`, `chmod()`,
/// mode-restricted `O_CREAT | O_EXCL` file creation, and `kill(pid, 0)`.
///
/// Durability hints are best-effort; temp file creation fails fast if
/// `O_CREAT | O_EXCL` is rejected so dangling symlinks can never be clobbered.
final bool _isDarwin = Platform.isMacOS || Platform.isIOS;

/// `O_CLOEXEC` differs between Darwin and Linux.
final _oCloExec = _isDarwin ? 0x1000000 : 0x80000;

/// `O_RDONLY | O_CLOEXEC`.
final int _oRdOnlyCloExec = _oCloExec;

/// `O_RDWR | O_CLOEXEC`.
final int _oRdWrCloExec = 0x2 | _oCloExec;

/// `O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC`.
final _oCreateExclCloExec = _isDarwin ? 0x1000A01 : 0x800C1;

/// Darwin `F_FULLFSYNC` `fcntl` command (`sys/fcntl.h`).
const _fFullFsync = 51;

/// POSIX `ESRCH` ("No such process"): `3` on Linux, Android, macOS, and iOS.
const _esrch = 3;

/// POSIX `ENOENT` / `ENOTDIR` on Linux, Android, macOS, and iOS.
const _enoent = 2;
const _enotdir = 20;

/// POSIX `ELOOP` differs between Linux (`40`) and Darwin (`62`).
final _eloop = _isDarwin ? 62 : 40;

/// Linux `statx` constants (`AT_FDCWD`, `AT_SYMLINK_NOFOLLOW`,
/// `STATX_BASIC_STATS`).
const _linuxAtFdCwd = -100;
const _linuxAtSymlinkNofollow = 0x100;
const _linuxStatxBasicStats = 0x07FF;

/// POSIX `S_IFMT` and `S_IFLNK` mode bits.
const _posixSIfmt = 0xF000;
const _posixSIflnk = 0xA000;

/// Reusable native buffer sizes for zero-allocation `statPath` calls.
const _statBufBytes = 256;
const _pathScratchBytes = 1024;

/// Low-level POSIX filesystem helpers used by the native I/O backend.
final class PosixFs {
  PosixFs._(
    this._open,
    this._fsync,
    this._fcntl,
    this._close,
    this._chmod,
    this._kill,
    this._errnoLoc,
    this._malloc,
    this._free,
    this._statx,
    this._darwinStat,
    this._darwinLstat,
  ) : _statBuf = _malloc(_statBufBytes).cast<Uint8>(),
      _pathBuf = _malloc(_pathScratchBytes).cast<Uint8>();

  static final PosixFs? _instance = _load();
  static Future<_SyncWorker>? _syncWorker;

  final _OpenDart _open;
  final _FdDart _fsync;
  final _FcntlDart? _fcntl;
  final _FdDart _close;
  final _PathIntDart _chmod;
  final _KillDart? _kill;
  final _ErrnoLocDart? _errnoLoc;
  final _MallocDart _malloc;
  final _FreeDart _free;
  final _StatxDart? _statx;
  final _DarwinStatDart? _darwinStat;
  final _DarwinStatDart? _darwinLstat;
  final Pointer<Uint8> _statBuf;
  final Pointer<Uint8> _pathBuf;
  late final _statView = _statBuf == nullptr
      ? ByteData(0)
      : ByteData.sublistView(_statBuf.asTypedList(_statBufBytes));
  late final Uint8List _pathScratch = _pathBuf == nullptr
      ? Uint8List(0)
      : _pathBuf.asTypedList(_pathScratchBytes);

  static PosixFs? _load() {
    if (Platform.isWindows) {
      return null;
    }
    // `mode_t` is `uint16_t` on Darwin and `uint32_t` on Linux/Android.
    for (final name in const [
      null,
      'libc.so.6',
      'libc.so',
      'libSystem.dylib',
    ]) {
      try {
        final lib = name == null
            ? DynamicLibrary.process()
            : DynamicLibrary.open(name);
        _FcntlDart? fcntl;
        if (_isDarwin) {
          try {
            fcntl = lib
                .lookupFunction<
                  Int32 Function(Int32, Int32, VarArgs<(Int32,)>),
                  _FcntlDart
                >('fcntl');
          } on Object {
            fcntl = null;
          }
        }
        _KillDart? killFn;
        _ErrnoLocDart? errnoFn;
        try {
          killFn = lib.lookupFunction<Int32 Function(Int32, Int32), _KillDart>(
            'kill',
          );
          errnoFn = lib
              .lookupFunction<Pointer<Int32> Function(), _ErrnoLocDart>(
                _isDarwin ? '__error' : '__errno_location',
              );
        } on Object {
          killFn = null;
          errnoFn = null;
        }
        _StatxDart? statxFn;
        _DarwinStatDart? darwinStatFn;
        _DarwinStatDart? darwinLstatFn;
        if (Platform.isLinux || Platform.isAndroid) {
          try {
            statxFn = lib
                .lookupFunction<
                  Int32 Function(
                    Int32,
                    Pointer<Uint8>,
                    Int32,
                    Uint32,
                    Pointer<Uint8>,
                  ),
                  _StatxDart
                >('statx');
          } on Object {
            statxFn = null;
          }
        } else if (_isDarwin) {
          final abi = Abi.current();
          final isArm64Darwin = abi == Abi.macosArm64 || abi == Abi.iosArm64;
          final isX64Darwin = abi == Abi.macosX64 || abi == Abi.iosX64;
          if (isArm64Darwin || isX64Darwin) {
            final statSymbol = isX64Darwin ? r'stat$INODE64' : 'stat';
            final lstatSymbol = isX64Darwin ? r'lstat$INODE64' : 'lstat';
            try {
              darwinStatFn = lib
                  .lookupFunction<
                    Int32 Function(Pointer<Uint8>, Pointer<Uint8>),
                    _DarwinStatDart
                  >(statSymbol);
            } on Object {
              darwinStatFn = null;
            }
            try {
              darwinLstatFn = lib
                  .lookupFunction<
                    Int32 Function(Pointer<Uint8>, Pointer<Uint8>),
                    _DarwinStatDart
                  >(lstatSymbol);
            } on Object {
              darwinLstatFn = null;
            }
          }
        }
        return PosixFs._(
          // `open` is variadic: bind the optional `mode` as a C vararg.
          lib.lookupFunction<
            Int32 Function(Pointer<Uint8>, Int32, VarArgs<(Int32,)>),
            _OpenDart
          >('open'),
          lib.lookupFunction<_FdNative, _FdDart>('fsync'),
          fcntl,
          lib.lookupFunction<_FdNative, _FdDart>('close'),
          _isDarwin
              ? lib.lookupFunction<
                  Int32 Function(Pointer<Uint8>, Uint16),
                  _PathIntDart
                >('chmod')
              : lib.lookupFunction<
                  Int32 Function(Pointer<Uint8>, Uint32),
                  _PathIntDart
                >('chmod'),
          killFn,
          errnoFn,
          lib.lookupFunction<Pointer<Void> Function(Size), _MallocDart>(
            'malloc',
          ),
          lib.lookupFunction<Void Function(Pointer<Void>), _FreeDart>('free'),
          statxFn,
          darwinStatFn,
          darwinLstatFn,
        );
      } on Object {
        // Try the next candidate library.
      }
    }
    return null;
  }

  /// Lazily spawns one persistent helper isolate for non-blocking `fsync` /
  /// `F_FULLFSYNC` calls. Uses per-request `RawReceivePort`s on the caller
  /// isolate so no port stays open when idle (never blocking process exit).
  ///
  /// A failed spawn is not cached (the next call retries), and a worker that
  /// has exited is replaced by a fresh one.
  static Future<_SyncWorker> _getSyncWorker() async {
    final existing = _syncWorker;
    if (existing != null) {
      try {
        final worker = await existing;
        if (!worker.exited) {
          return worker;
        }
      } on Object {
        // Spawn failed earlier: retry below.
      }
      if (identical(_syncWorker, existing)) {
        _syncWorker = null;
      }
    }
    return _syncWorker ??= _spawnWorker();
  }

  static Future<_SyncWorker> _spawnWorker() async {
    final ready = Completer<_SyncWorker>();
    final handshake = RawReceivePort();
    // Watches for the worker's exit without keeping this isolate alive.
    final exitPort = RawReceivePort()..keepIsolateAlive = false;
    _SyncWorker? worker;

    void onHandshake(Object? message) {
      handshake.close();
      if (ready.isCompleted) {
        return;
      }
      if (message is SendPort) {
        final started = worker = _SyncWorker(message);
        ready.complete(started);
      } else {
        ready.completeError(
          StateError('Unexpected sync worker handshake: $message'),
        );
      }
    }

    void onExit(Object? _) {
      exitPort.close();
      handshake.close();
      if (!ready.isCompleted) {
        ready.completeError(StateError('Sync worker exited during startup'));
      }
      worker?._markExited();
    }

    handshake.handler = onHandshake;
    exitPort.handler = onExit;

    final Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        _syncWorkerMain,
        handshake.sendPort,
        onExit: exitPort.sendPort,
      );
    } on Object {
      handshake.close();
      exitPort.close();
      rethrow;
    }
    return (await ready.future)..isolate = isolate;
  }

  /// Kills the background sync isolate (if running) to exercise recovery.
  @visibleForTesting
  static Future<void> debugKillSyncWorker() async {
    final current = _syncWorker;
    if (current == null) {
      return;
    }
    try {
      (await current).isolate?.kill(priority: Isolate.immediate);
    } on Object {
      // No live worker to kill.
    }
  }

  static void _syncWorkerMain(SendPort initReply) {
    final inbox = ReceivePort();
    initReply.send(inbox.sendPort);
    inbox.listen((message) {
      if (message is! List<Object?> || message.length != 2) {
        return;
      }
      final reply = message[0]! as SendPort;
      final payload = message[1];
      try {
        if (payload is int) {
          syncFd(payload);
        } else if (payload is String) {
          syncDirectory(payload);
        }
      } on Object {
        // Best-effort durability hint.
      }
      reply.send(null);
    });
  }

  static Future<void> _sendToSyncWorker(Object payload) async {
    final _SyncWorker worker;
    try {
      worker = await _getSyncWorker();
    } on Object {
      // No helper isolate available: sync on this isolate rather than
      // silently skipping durability.
      _syncInline(payload);
      return;
    }
    // Checked synchronously before registering, so an exit observed later
    // always fails this request instead of leaving it waiting forever.
    if (worker.exited) {
      _syncInline(payload);
      return;
    }
    final done = Completer<void>();
    final reply = RawReceivePort();
    reply.handler = (_) {
      reply.close();
      worker._pending.remove(done);
      if (!done.isCompleted) {
        done.complete();
      }
    };
    worker._pending.add(done);
    worker.port.send(<Object>[reply.sendPort, payload]);
    try {
      await done.future;
    } on Object {
      // The worker exited before answering; the sync may never have run.
      reply.close();
      _syncInline(payload);
    }
  }

  static void _syncInline(Object payload) {
    if (payload is int) {
      syncFd(payload);
    } else if (payload is String) {
      syncDirectory(payload);
    }
  }

  /// Calls [action] with [path] as a NUL-terminated native string, using the
  /// reusable scratch buffer when [preEncodedNul] fits to avoid allocations.
  int _withCString(
    String path,
    int Function(Pointer<Uint8> cPath) action, {
    Uint8List? preEncodedNul,
  }) {
    if (preEncodedNul != null &&
        _pathBuf != nullptr &&
        preEncodedNul.length <= _pathScratchBytes) {
      _pathScratch.setRange(0, preEncodedNul.length, preEncodedNul);
      return action(_pathBuf);
    }
    final encoded = preEncodedNul ?? utf8.encode(path);
    final hasNul = preEncodedNul != null;
    final len = hasNul ? encoded.length : encoded.length + 1;
    if (_pathBuf != nullptr && len <= _pathScratchBytes) {
      _pathScratch.setRange(0, encoded.length, encoded);
      if (!hasNul) {
        _pathScratch[encoded.length] = 0;
      }
      return action(_pathBuf);
    }
    final ptr = _malloc(len).cast<Uint8>();
    if (ptr == nullptr) {
      return -1;
    }
    try {
      final view = ptr.asTypedList(len)..setRange(0, encoded.length, encoded);
      if (!hasNul) {
        view[encoded.length] = 0;
      }
      return action(ptr);
    } finally {
      _free(ptr.cast());
    }
  }

  /// Populates [out] with the live metadata of [path].
  ///
  /// Uses zero-allocation `statx(2)` on Linux/Android and 64-bit
  /// `stat(2)`/`lstat(2)` on Darwin so device/inode, symlink mode, and
  /// nanosecond timestamps are inspected without Dart heap or `malloc` churn,
  /// falling back cleanly to `FileStat.statSync` / `FileSystemEntity.typeSync`
  /// on Windows or kernels without `statx`.
  static void statPath(
    String path,
    PathStatSnapshot out, {
    Uint8List? utf8PathNul,
    bool followLinks = true,
  }) {
    final fs = _instance;
    if (fs != null && fs._statBuf != nullptr) {
      final statxFn = fs._statx;
      if (statxFn != null) {
        try {
          final rc = fs._withCString(
            path,
            (cPath) => statxFn(
              _linuxAtFdCwd,
              cPath,
              followLinks ? 0 : _linuxAtSymlinkNofollow,
              _linuxStatxBasicStats,
              fs._statBuf,
            ),
            preEncodedNul: utf8PathNul,
          );
          if (rc == 0) {
            final v = fs._statView;
            final mode = v.getUint16(28, .host);
            final devMajor = v.getUint32(136, .host);
            final devMinor = v.getUint32(140, .host);
            out
              ..exists = true
              ..isSymlink = (mode & _posixSIfmt) == _posixSIflnk
              ..hasInode = true
              ..dev = (devMajor << 32) | devMinor
              ..ino = v.getUint64(32, .host)
              ..size = v.getUint64(40, .host)
              // Linux struct statx: 64=atime, 80=btime, 96=ctime, 112=mtime.
              ..ctimeSec = v.getInt64(96, .host)
              ..ctimeNsec = v.getUint32(104, .host)
              ..mtimeSec = v.getInt64(112, .host)
              ..mtimeNsec = v.getUint32(120, .host);
            return;
          }
          final err = fs._errnoLoc?.call().value;
          if (err == _enoent || err == _enotdir || err == _eloop) {
            out
              ..exists = false
              ..isSymlink = false;
            return;
          }
        } on Object {
          // Fall through to FileStat.statSync.
        }
      } else {
        final darwinStat = followLinks ? fs._darwinStat : fs._darwinLstat;
        if (darwinStat != null) {
          try {
            final rc = fs._withCString(
              path,
              (cPath) => darwinStat(cPath, fs._statBuf),
              preEncodedNul: utf8PathNul,
            );
            if (rc == 0) {
              final v = fs._statView;
              final mode = v.getUint16(4, .host);
              out
                ..exists = true
                ..isSymlink = (mode & _posixSIfmt) == _posixSIflnk
                ..hasInode = true
                ..dev = v.getInt32(0, .host)
                ..ino = v.getUint64(8, .host)
                ..mtimeSec = v.getInt64(48, .host)
                ..mtimeNsec = v.getInt64(56, .host)
                ..ctimeSec = v.getInt64(64, .host)
                ..ctimeNsec = v.getInt64(72, .host)
                ..size = v.getInt64(96, .host);
              return;
            }
            final err = fs._errnoLoc?.call().value;
            if (err == _enoent || err == _enotdir || err == _eloop) {
              out
                ..exists = false
                ..isSymlink = false;
              return;
            }
          } on Object {
            // Fall through to FileStat.statSync.
          }
        }
      }
    }

    if (!followLinks) {
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        out
          ..exists = false
          ..isSymlink = false;
        return;
      }
      if (type == FileSystemEntityType.link) {
        out
          ..exists = true
          ..isSymlink = true
          ..hasInode = false
          ..dev = 0
          ..ino = 0
          ..size = 0
          ..mtimeSec = 0
          ..mtimeNsec = 0
          ..ctimeSec = 0
          ..ctimeNsec = 0;
        return;
      }
    }

    final stat = FileStat.statSync(path);
    if (stat.type == FileSystemEntityType.notFound) {
      out
        ..exists = false
        ..isSymlink = false;
      return;
    }
    out
      ..exists = true
      ..isSymlink = false
      ..hasInode = false
      ..dev = 0
      ..ino = 0
      ..size = stat.size
      ..mtimeSec = stat.modified.microsecondsSinceEpoch
      ..mtimeNsec = 0
      ..ctimeSec = stat.changed.microsecondsSinceEpoch
      ..ctimeNsec = 0;
  }

  void _syncFd(int fd) {
    final fcntl = _fcntl;
    if (_isDarwin && fcntl != null && fcntl(fd, _fFullFsync, 0) == 0) {
      return;
    }
    _fsync(fd);
  }

  /// Opens a companion file descriptor on [filePath] for repeated
  /// `fcntl(fd, F_FULLFSYNC)` calls on Darwin without opening/closing a
  /// descriptor on every commit. Returns `-1` on non-Darwin platforms or error.
  static int openDarwinSyncFd(String filePath) {
    if (!_isDarwin) {
      return -1;
    }
    final fs = _instance;
    if (fs == null) {
      return -1;
    }
    try {
      var fd = fs._withCString(
        filePath,
        (cPath) => fs._open(cPath, _oRdWrCloExec, 0),
      );
      if (fd < 0) {
        fd = fs._withCString(
          filePath,
          (cPath) => fs._open(cPath, _oRdOnlyCloExec, 0),
        );
      }
      return fd;
    } on Object {
      return -1;
    }
  }

  /// Closes a raw POSIX file descriptor previously opened by
  /// [openDarwinSyncFd].
  static void closeFd(int fd) {
    if (fd < 0) {
      return;
    }
    final fs = _instance;
    if (fs == null) {
      return;
    }
    try {
      fs._close(fd);
    } on Object {
      // Best-effort close.
    }
  }

  /// Issues `fcntl(fd, F_FULLFSYNC)` (with `fsync` fallback) synchronously on
  /// an already-open descriptor [fd].
  static void syncFd(int fd) {
    if (fd < 0) {
      return;
    }
    final fs = _instance;
    if (fs == null) {
      return;
    }
    try {
      fs._syncFd(fd);
    } on Object {
      // Best-effort durability hint.
    }
  }

  /// Issues [syncFd] on the persistent background sync worker isolate so
  /// repeated `flush()` calls never spawn isolates or stall the UI isolate.
  static Future<void> syncFdAsync(int fd) async {
    if (fd < 0 || _instance == null) {
      return;
    }
    await _sendToSyncWorker(fd);
  }

  /// Flushes the directory entry table of [directoryPath] to stable storage
  /// so a just-created or just-renamed file survives power loss.
  static void syncDirectory(String directoryPath) {
    final fs = _instance;
    if (fs == null) {
      return;
    }
    try {
      final fd = fs._withCString(
        directoryPath,
        (cPath) => fs._open(cPath, _oRdOnlyCloExec, 0),
      );
      if (fd < 0) {
        return;
      }
      try {
        fs._syncFd(fd);
      } finally {
        fs._close(fd);
      }
    } on Object {
      // Best-effort durability hint.
    }
  }

  /// Runs [syncDirectory] on the persistent helper isolate so a slow disk
  /// never stalls the calling (e.g. Flutter UI) isolate.
  static Future<void> syncDirectoryAsync(String directoryPath) async {
    if (_instance == null) {
      return;
    }
    await _sendToSyncWorker(directoryPath);
  }

  /// Returns `true` ONLY when [targetPid] is proven dead via POSIX
  /// `kill(targetPid, 0)` returning `-1` with `errno == ESRCH`.
  ///
  /// Returns `false` if [targetPid] is alive, owned by another user (`EPERM`),
  /// equals the current process PID, or cannot be checked on this platform.
  static bool isProcessDefinitelyDead(int targetPid) {
    if (targetPid <= 0 || targetPid == pid) {
      return false;
    }
    final fs = _instance;
    final killFn = fs?._kill;
    final errnoFn = fs?._errnoLoc;
    if (killFn == null || errnoFn == null) {
      return false;
    }
    try {
      final rc = killFn(targetPid, 0);
      if (rc == 0) {
        return false;
      }
      return errnoFn().value == _esrch;
    } on Object {
      return false;
    }
  }

  /// Creates an empty temporary file at [path] born with mode `0600` using
  /// `O_CREAT | O_EXCL` (never following symlinks) and then applies
  /// `mode & 0o777` (if provided) before any bytes are written.
  ///
  /// Throws [FileSystemException] if exclusive creation fails (for example if
  /// an attacker or concurrent process placed a dangling symlink at [path]).
  static void createPrivateTempFile(String path, {int? mode}) {
    final existingType = FileSystemEntity.typeSync(path, followLinks: false);
    if (existingType == FileSystemEntityType.link) {
      Link(path).deleteSync();
    } else if (existingType == FileSystemEntityType.file) {
      File(path).deleteSync();
    } else if (existingType != FileSystemEntityType.notFound) {
      throw FileSystemException(
        'Refusing to overwrite non-file entity at temporary path',
        path,
      );
    }

    final file = File(path);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }

    final fs = _instance;
    if (fs == null) {
      file.createSync(exclusive: true);
      return;
    }

    final fd = fs._withCString(
      path,
      (cPath) => fs._open(cPath, _oCreateExclCloExec, 0x180),
    );
    if (fd < 0) {
      throw FileSystemException(
        'Failed to exclusively create private temporary file',
        path,
      );
    }
    fs._close(fd);
    if (mode != null) {
      chmod(path, mode & 0x1FF);
    }
  }

  /// Sets the permission bits of [path] to `mode & 0o777`.
  static void chmod(String path, int mode) {
    final fs = _instance;
    if (fs == null) {
      return;
    }
    try {
      fs._withCString(path, (cPath) => fs._chmod(cPath, mode & 0x1FF));
    } on Object {
      // Best-effort permission preservation.
    }
  }
}

/// Handle to the background sync isolate and its outstanding requests.
final class _SyncWorker {
  _SyncWorker(this.port);

  final SendPort port;
  final Set<Completer<void>> _pending = {};

  /// The worker isolate, for [PosixFs.debugKillSyncWorker].
  Isolate? isolate;
  var _exited = false;

  /// `true` once the worker isolate has terminated.
  bool get exited => _exited;

  /// Fails every outstanding request so its caller re-runs the sync inline
  /// instead of waiting forever for a reply that will never come.
  void _markExited() {
    _exited = true;
    final pending = _pending.toList();
    _pending.clear();
    for (final request in pending) {
      if (!request.isCompleted) {
        request.completeError(StateError('Sync worker exited'));
      }
    }
  }
}

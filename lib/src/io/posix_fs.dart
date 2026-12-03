import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

typedef _OpenDart = int Function(Pointer<Uint8> path, int flags, int mode);
typedef _PathIntDart = int Function(Pointer<Uint8> path, int value);
typedef _FdNative = Int32 Function(Int32 fd);
typedef _FdDart = int Function(int fd);
typedef _KillDart = int Function(int pid, int sig);
typedef _ErrnoLocDart = Pointer<Int32> Function();
typedef _FcntlDart = int Function(int fd, int cmd, int arg);
typedef _MallocDart = Pointer<Void> Function(int size);
typedef _FreeDart = void Function(Pointer<Void> ptr);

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
  );

  static final PosixFs? _instance = _load();
  static Future<SendPort>? _syncWorkerPort;

  final _OpenDart _open;
  final _FdDart _fsync;
  final _FcntlDart? _fcntl;
  final _FdDart _close;
  final _PathIntDart _chmod;
  final _KillDart? _kill;
  final _ErrnoLocDart? _errnoLoc;
  final _MallocDart _malloc;
  final _FreeDart _free;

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
  static Future<SendPort> _getSyncWorker() =>
      _syncWorkerPort ??= _spawnWorker();

  static Future<SendPort> _spawnWorker() async {
    final ready = Completer<SendPort>();
    final port = RawReceivePort();
    void onReady(Object? message) {
      port.close();
      if (message is SendPort) {
        ready.complete(message);
      } else {
        ready.completeError(
          StateError('Unexpected sync worker handshake: $message'),
        );
      }
    }

    port.handler = onReady;
    await Isolate.spawn(_syncWorkerMain, port.sendPort);
    return ready.future;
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
    try {
      final worker = await _getSyncWorker();
      final done = Completer<void>();
      final reply = RawReceivePort();
      reply.handler = (_) {
        reply.close();
        if (!done.isCompleted) {
          done.complete();
        }
      };
      worker.send(<Object>[reply.sendPort, payload]);
      await done.future;
    } on Object {
      // Best-effort durability hint.
    }
  }

  /// Calls [action] with [path] as a NUL-terminated native string.
  int _withCString(String path, int Function(Pointer<Uint8> cPath) action) {
    final encoded = utf8.encode(path);
    final ptr = _malloc(encoded.length + 1).cast<Uint8>();
    if (ptr == nullptr) {
      return -1;
    }
    try {
      ptr.asTypedList(encoded.length + 1)
        ..setAll(0, encoded)
        ..[encoded.length] = 0;
      return action(ptr);
    } finally {
      _free(ptr.cast());
    }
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

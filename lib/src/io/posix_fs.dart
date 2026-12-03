import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

typedef _OpenDart = int Function(Pointer<Uint8> path, int flags, int mode);
typedef _PathIntDart = int Function(Pointer<Uint8> path, int value);
typedef _FdNative = Int32 Function(Int32 fd);
typedef _FdDart = int Function(int fd);
typedef _FcntlDart = int Function(int fd, int cmd, int arg);
typedef _MallocDart = Pointer<Void> Function(int size);
typedef _FreeDart = void Function(Pointer<Void> ptr);

/// Minimal libc bindings for durability and permission operations `dart:io`
/// lacks: `fsync()` / Darwin `F_FULLFSYNC`, `chmod()`, and mode-restricted
/// file creation.
///
/// Every operation is best-effort: on Windows, on platforms where libc cannot
/// be resolved, or when a call fails, it falls back safely without throwing.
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

/// Low-level POSIX filesystem helpers used by the native I/O backend.
final class PosixFs {
  PosixFs._(
    this._open,
    this._fsync,
    this._fcntl,
    this._close,
    this._chmod,
    this._malloc,
    this._free,
  );

  static final PosixFs? _instance = _load();

  final _OpenDart _open;
  final _FdDart _fsync;
  final _FcntlDart? _fcntl;
  final _FdDart _close;
  final _PathIntDart _chmod;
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

  /// Runs [syncDirectory] on a helper isolate so a slow disk never stalls the
  /// calling (e.g. Flutter UI) isolate.
  ///
  /// Never throws: it runs after an already-completed `rename()`, where an
  /// error would wrongly report the compaction as failed.
  static Future<void> syncDirectoryAsync(String directoryPath) async {
    if (_instance == null) {
      return;
    }
    try {
      await Isolate.run(() => syncDirectory(directoryPath));
    } on Object {
      // Best-effort durability hint.
    }
  }

  /// Issues `fcntl(fd, F_FULLFSYNC)` on macOS/iOS so writes flush past the
  /// drive's volatile write cache. No-op on other platforms.
  static void fullSyncFileOnDarwin(String filePath) {
    if (!_isDarwin) {
      return;
    }
    final fs = _instance;
    if (fs == null) {
      return;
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
      if (fd < 0) {
        return;
      }
      try {
        fs._syncFd(fd);
      } finally {
        fs._close(fd);
      }
    } on Object {
      // Best-effort Darwin full-sync hint.
    }
  }

  /// Runs [fullSyncFileOnDarwin] on a helper isolate to avoid stalling the
  /// calling isolate. No-op on non-Darwin platforms.
  static Future<void> fullSyncFileOnDarwinAsync(String filePath) async {
    if (!_isDarwin || _instance == null) {
      return;
    }
    try {
      await Isolate.run(() => fullSyncFileOnDarwin(filePath));
    } on Object {
      // Best-effort Darwin full-sync hint.
    }
  }

  /// Creates an empty temporary file at [path] born with mode `0600` (so
  /// sensitive data is never world-readable while being written) and then
  /// applies [mode] (if provided) before any bytes are written.
  static void createPrivateTempFile(String path, {int? mode}) {
    final file = File(path);
    if (file.existsSync()) {
      file.deleteSync();
    }
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    final fs = _instance;
    if (fs == null) {
      file.createSync();
      return;
    }
    try {
      final fd = fs._withCString(
        path,
        (cPath) => fs._open(cPath, _oCreateExclCloExec, 0x180),
      );
      if (fd >= 0) {
        fs._close(fd);
      } else if (!file.existsSync()) {
        file.createSync();
        chmod(path, 0x180);
      }
      if (mode != null) {
        chmod(path, mode);
      }
    } on Object {
      if (!file.existsSync()) {
        file.createSync();
      }
      if (mode != null) {
        chmod(path, mode);
      }
    }
  }

  /// Sets the permission bits of [path] to [mode] (`st_mode & 0o777`).
  static void chmod(String path, int mode) {
    final fs = _instance;
    if (fs == null) {
      return;
    }
    try {
      fs._withCString(path, (cPath) => fs._chmod(cPath, mode & 0xFFF));
    } on Object {
      // Best-effort permission preservation.
    }
  }
}

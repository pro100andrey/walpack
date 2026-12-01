import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

typedef _OpenDart = int Function(Pointer<Uint8> path, int flags, int mode);
typedef _PathIntDart = int Function(Pointer<Uint8> path, int value);
typedef _FdNative = Int32 Function(Int32 fd);
typedef _FdDart = int Function(int fd);
typedef _MallocDart = Pointer<Void> Function(int size);
typedef _FreeDart = void Function(Pointer<Void> ptr);

/// Minimal libc bindings for durability operations `dart:io` lacks:
/// `fsync()` of a directory and `chmod()`.
///
/// Every operation is best-effort: on Windows, on platforms where libc cannot
/// be resolved, or when a call fails, it silently does nothing (the caller is
/// never worse off than without it).
/// `O_RDONLY | O_CLOEXEC` (`O_CLOEXEC` differs between Darwin and Linux).
final _oRdOnlyCloExec = Platform.isMacOS || Platform.isIOS
    ? 0x1000000
    : 0x80000;

final class PosixFs {
  PosixFs._(
    this._open,
    this._fsync,
    this._close,
    this._chmod,
    this._malloc,
    this._free,
  );

  static final PosixFs? _instance = _load();

  final _OpenDart _open;
  final _FdDart _fsync;
  final _FdDart _close;
  final _PathIntDart _chmod;
  final _MallocDart _malloc;
  final _FreeDart _free;

  static PosixFs? _load() {
    if (Platform.isWindows) {
      return null;
    }
    // `mode_t` is `uint16_t` on Darwin and `uint32_t` on Linux/Android.
    final isDarwin = Platform.isMacOS || Platform.isIOS;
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
        return PosixFs._(
          // `open` is variadic: bind the optional `mode` as a C vararg.
          lib.lookupFunction<
            Int32 Function(Pointer<Uint8>, Int32, VarArgs<(Int32,)>),
            _OpenDart
          >('open'),
          lib.lookupFunction<_FdNative, _FdDart>('fsync'),
          lib.lookupFunction<_FdNative, _FdDart>('close'),
          isDarwin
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
        fs._fsync(fd);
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

  /// Sets the permission bits of [path] to [mode] (`st_mode & 0o7777`).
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

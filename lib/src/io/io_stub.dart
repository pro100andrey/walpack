import '../backend/storage_backend.dart';

/// Opens a native filesystem [StorageBackend] at [path].
///
/// Always throws [UnsupportedError] on Web/WASM targets where `dart:io` is
/// unavailable.
Future<StorageBackend> openNativeFileBackend(
  String path, {
  required bool createIfMissing,
  required bool readOnly,
}) => Future<StorageBackend>.error(
  UnsupportedError('File I/O is not supported on this platform'),
);

/// Creates the default [LockStrategy] for a file at [path].
LockStrategy defaultNativeLockStrategy(
  String path, {
  required bool readOnly,
}) => const NoLockStrategy();

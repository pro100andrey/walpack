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
  UnsupportedError(
    'WalPack.openFile requires dart:io, which is unavailable on Web/WASM. '
    'Use WalPack.inMemory (persist via exportBytes / initialBytes) or '
    'WalPack.open with a custom StorageBackend (e.g. OPFS or IndexedDB).',
  ),
);

/// Creates the default [LockStrategy] for a file at [path].
LockStrategy defaultNativeLockStrategy(
  String path, {
  required bool readOnly,
  Duration? timeout,
}) => const NoLockStrategy();

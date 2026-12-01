/// Base exception for all errors thrown by `walpack`.
sealed class WalPackException implements Exception {
  /// Creates a [WalPackException] with a descriptive [message].
  const WalPackException(this.message, [this.cause]);

  /// Human-readable description of the failure.
  final String message;

  /// Optional underlying error or cause.
  final Object? cause;

  /// Short diagnostic type label used in [toString].
  String get _kindName;

  @override
  String toString() =>
      cause == null ? '$_kindName: $message' : '$_kindName: $message ($cause)';
}

/// Thrown when file headers, TOC entries, WAL frames, or chunk checksums fail
/// validation and indicate binary corruption.
final class WalPackCorruptException extends WalPackException {
  /// Creates a [WalPackCorruptException].
  const WalPackCorruptException(super.message, [super.cause]);

  @override
  String get _kindName => 'WalPackCorruptException';
}

/// Thrown when opening an existing container that does not exist and
/// `createIfMissing` is `false`.
final class WalPackNotFoundException extends WalPackException {
  /// Creates a [WalPackNotFoundException].
  const WalPackNotFoundException(this.path, [Object? cause])
    : super('Container not found: $path', cause);

  /// Missing container path or identifier.
  final String path;

  @override
  String get _kindName => 'WalPackNotFoundException';
}

/// Thrown when the file's format version is newer or unsupported by this
/// version of `walpack`.
final class WalPackUnsupportedVersionException extends WalPackException {
  /// Creates a [WalPackUnsupportedVersionException].
  const WalPackUnsupportedVersionException(this.foundVersion, this.maxSupported)
    : super(
        'Unsupported walpack format version $foundVersion '
        '(max supported: $maxSupported)',
      );

  /// Format version found in the file's superblock.
  final int foundVersion;

  /// Highest format version supported by this library.
  final int maxSupported;

  @override
  String get _kindName => 'WalPackUnsupportedVersionException';
}

/// Thrown when the container's 4-byte application identifier does not match the
/// caller's `expectedAppId`.
final class WalPackAppIdMismatchException extends WalPackException {
  /// Creates a [WalPackAppIdMismatchException].
  const WalPackAppIdMismatchException(this.expected, this.actual)
    : super(
        'Application ID mismatch: expected "$expected", found "$actual"',
      );

  /// Expected 4-byte application ID.
  final String expected;

  /// Actual 4-byte application ID stored in the superblock.
  final String actual;

  @override
  String get _kindName => 'WalPackAppIdMismatchException';
}

/// Thrown when a chunk codec is missing or compressed data cannot be decoded.
final class WalPackCodecException extends WalPackException {
  /// Creates a [WalPackCodecException].
  const WalPackCodecException(super.message, [super.cause]);

  @override
  String get _kindName => 'WalPackCodecException';
}

/// Thrown when an operation is attempted on a closed `WalPack` instance.
final class WalPackClosedException extends WalPackException {
  /// Creates a [WalPackClosedException].
  const WalPackClosedException() : super('WalPack handle has been closed');

  @override
  String get _kindName => 'WalPackClosedException';
}

/// Thrown when a mutating operation is attempted on a read-only `WalPack`
/// instance.
final class WalPackReadOnlyException extends WalPackException {
  /// Creates a [WalPackReadOnlyException].
  const WalPackReadOnlyException()
    : super('Cannot mutate a WalPack opened in read-only mode');

  @override
  String get _kindName => 'WalPackReadOnlyException';
}

/// Thrown when an underlying storage or file lock cannot be acquired or fails.
final class WalPackLockException extends WalPackException {
  /// Creates a [WalPackLockException].
  const WalPackLockException(super.message, [super.cause]);

  @override
  String get _kindName => 'WalPackLockException';
}

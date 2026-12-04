/// Base exception for all runtime failures thrown by `walpack` (storage,
/// format, locks, codecs, conflicts).
///
/// Programming errors (invalid arguments, oversized transactions, misuse of
/// builders) are reported as [ArgumentError], [RangeError], or [StateError]
/// instead, following Dart conventions. The complete set of subtypes is:
/// [WalPackCorruptException], [WalPackNotFoundException],
/// [WalPackUnsupportedException], [WalPackUnsupportedVersionException],
/// [WalPackAppIdMismatchException], [WalPackCodecException],
/// [WalPackClosedException], [WalPackReadOnlyException],
/// [WalPackLockException], and [WalPackConflictException].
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
  const WalPackCorruptException(super.message, [super.cause, this.path]);

  /// Path of the affected container file, when known.
  final String? path;

  /// Returns a copy of this exception annotated with the container [path].
  WalPackCorruptException withPath(String path) =>
      this.path != null ? this : WalPackCorruptException(message, cause, path);

  @override
  String get _kindName => 'WalPackCorruptException';

  @override
  String toString() {
    final base = super.toString();
    return path == null ? base : '$base [file: $path]';
  }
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

/// Thrown when a container uses a format version, incompatible flag, frame
/// type, or 64-bit value (e.g. >53-bit integer on JavaScript) not supported by
/// this reader or platform.
base class WalPackUnsupportedException extends WalPackException {
  /// Creates a [WalPackUnsupportedException].
  const WalPackUnsupportedException(super.message, [super.cause]);

  @override
  String get _kindName => 'WalPackUnsupportedException';
}

/// Thrown when the file's format version is newer or unsupported by this
/// version of `walpack`.
final class WalPackUnsupportedVersionException
    extends WalPackUnsupportedException {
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
        'Application ID mismatch: expected "$expected", found '
        '${actual == null ? '(none)' : '"$actual"'}',
      );

  /// Expected 4-byte application ID.
  final String expected;

  /// Actual 4-byte application ID stored in the superblock (`null` if the
  /// container has none).
  final String? actual;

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

/// Thrown when an underlying storage or file lock cannot be acquired (including
/// a lock timeout) or fails.
final class WalPackLockException extends WalPackException {
  /// Creates a [WalPackLockException].
  const WalPackLockException(super.message, [super.cause]);

  @override
  String get _kindName => 'WalPackLockException';
}

/// Thrown by `WalPack.commitWithRetry` when every attempt hit an optimistic
/// concurrency conflict.
final class WalPackConflictException extends WalPackException {
  /// Creates a [WalPackConflictException].
  const WalPackConflictException({
    required this.attempts,
    required this.expectedSeq,
    required this.actualSeq,
  }) : super(
         'Commit conflicted on all $attempts attempts '
         '(last expected seq $expectedSeq, actual $actualSeq)',
       );

  /// Number of attempts made.
  final int attempts;

  /// Sequence number expected by the last attempt.
  final int expectedSeq;

  /// Sequence number found by the last attempt.
  final int actualSeq;

  @override
  String get _kindName => 'WalPackConflictException';
}

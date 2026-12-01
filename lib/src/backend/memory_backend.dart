import 'dart:typed_data';

import 'storage_backend.dart';

/// Fast, pure-Dart in-memory [StorageBackend] backed by a growable [Uint8List].
///
/// Works identically across Native VM, WASM, and Web targets.
final class MemoryStorageBackend implements FastCopyStorageBackend {
  /// Creates an empty [MemoryStorageBackend] with [initialCapacity].
  MemoryStorageBackend({int initialCapacity = 4096})
    : _buffer = Uint8List(initialCapacity < 64 ? 64 : initialCapacity),
      _length = 0;

  /// Creates a [MemoryStorageBackend] initialized with a copy of [bytes].
  MemoryStorageBackend.fromBytes(Uint8List bytes)
    : _buffer = Uint8List(bytes.length < 64 ? 64 : bytes.length)
        ..setRange(0, bytes.length, bytes),
      _length = bytes.length;

  Uint8List _buffer;
  int _length;
  var _closed = false;

  /// Returns an exact-length copy of the current container bytes.
  Uint8List toBytes() => _buffer.sublist(0, _length);

  /// Returns a zero-copy view of the current valid container bytes.
  ///
  /// The returned view is only valid until the next mutating operation.
  Uint8List bytesView() => Uint8List.sublistView(_buffer, 0, _length);

  void _ensureOpen() {
    if (_closed) {
      throw StateError('MemoryStorageBackend has been closed');
    }
  }

  void _ensureCapacity(int requiredBytes) {
    if (requiredBytes <= _buffer.length) {
      return;
    }
    var nextCap = _buffer.length + (_buffer.length >> 1);
    if (nextCap < requiredBytes) {
      nextCap = requiredBytes;
    }
    nextCap = (nextCap + 63) & ~63;
    _buffer = Uint8List(nextCap)..setRange(0, _length, _buffer);
  }

  @override
  Future<int> length() async {
    _ensureOpen();
    return _length;
  }

  @override
  Future<Uint8List> readAt(int offset, int length) async {
    _ensureOpen();
    if (offset < 0 || length < 0 || offset + length > _length) {
      throw RangeError(
        'Invalid read range [$offset, ${offset + length}) for length $_length',
      );
    }
    if (length == 0) {
      return Uint8List(0);
    }
    return _buffer.sublist(offset, offset + length);
  }

  @override
  Future<void> writeSegmentsAt(int offset, List<Uint8List> segments) async {
    _ensureOpen();
    if (offset < 0) {
      throw RangeError.value(offset, 'offset', 'Must be non-negative');
    }

    var totalBytes = 0;
    for (final seg in segments) {
      totalBytes += seg.length;
    }

    final end = offset + totalBytes;
    _ensureCapacity(end);
    if (offset > _length) {
      _buffer.fillRange(_length, offset, 0);
    }

    var cursor = offset;
    for (final seg in segments) {
      if (seg.isEmpty) {
        continue;
      }
      _buffer.setRange(cursor, cursor + seg.length, seg);
      cursor += seg.length;
    }

    if (end > _length) {
      _length = end;
    }
  }

  @override
  Future<void> truncate(int newLength) async {
    _ensureOpen();
    if (newLength < 0) {
      throw RangeError.value(newLength, 'newLength', 'Must be non-negative');
    }
    if (newLength > _length) {
      _ensureCapacity(newLength);
      _buffer.fillRange(_length, newLength, 0);
    }
    _length = newLength;
  }

  @override
  Future<void> flush() async {
    _ensureOpen();
  }

  @override
  Future<void> atomicReplace(
    Future<void> Function(StorageBackend temp) buildTemp,
  ) async {
    _ensureOpen();
    final temp = MemoryStorageBackend();
    await buildTemp(temp);
    _buffer = temp._buffer;
    _length = temp._length;
  }

  @override
  Future<void> copyRangeTo({
    required int sourceOffset,
    required int length,
    required StorageBackend dest,
    required int destOffset,
  }) async {
    _ensureOpen();
    if (sourceOffset < 0 || length < 0 || destOffset < 0) {
      throw RangeError(
        'Negative copy argument: sourceOffset=$sourceOffset, '
        'length=$length, destOffset=$destOffset',
      );
    }
    if (length == 0) {
      return;
    }
    if (sourceOffset + length > _length) {
      throw RangeError(
        'Invalid copy range [$sourceOffset, ${sourceOffset + length}) '
        'for length $_length',
      );
    }
    await dest.writeSegmentsAt(
      destOffset,
      [Uint8List.sublistView(_buffer, sourceOffset, sourceOffset + length)],
    );
  }

  @override
  Future<void> reopen() async {
    _ensureOpen();
  }

  @override
  Future<void> close() async {
    _closed = true;
  }
}

/// Exception thrown intentionally by [FaultInjectionBackend] to simulate
/// crashes or I/O failures mid-operation.
final class InjectedFaultException implements Exception {
  /// Creates an [InjectedFaultException] with [message].
  const InjectedFaultException(this.message);

  /// Description of the injected fault.
  final String message;

  @override
  String toString() => 'InjectedFaultException: $message';
}

/// Delegating [StorageBackend] wrapper that injects partial writes, mid-write
/// crashes, and compaction swap failures for deterministic crash-safety tests.
final class FaultInjectionBackend implements StorageBackend {
  /// Wraps [inner] with configurable fault injection triggers.
  FaultInjectionBackend(this.inner);

  /// Underlying real backend.
  final StorageBackend inner;

  /// If non-null, truncates the next write to at most this many bytes before
  /// throwing [InjectedFaultException], simulating a torn write / power loss.
  int? failAfterBytesInNextWrite;

  /// If `true`, fails inside [atomicReplace] right after `buildTemp` completes
  /// (before swapping), leaving the live container untouched.
  var failBeforeAtomicSwap = false;

  /// If `true`, throws immediately on [flush].
  var failOnFlush = false;

  /// Total [writeSegmentsAt] calls forwarded so far.
  var writeCallCount = 0;

  @override
  Future<int> length() => inner.length();

  @override
  Future<Uint8List> readAt(int offset, int length) =>
      inner.readAt(offset, length);

  @override
  Future<void> writeSegmentsAt(int offset, List<Uint8List> segments) async {
    writeCallCount++;
    final limit = failAfterBytesInNextWrite;
    if (limit == null) {
      await inner.writeSegmentsAt(offset, segments);
      return;
    }

    failAfterBytesInNextWrite = null;
    if (limit > 0) {
      final partial = <Uint8List>[];
      var remaining = limit;
      for (final seg in segments) {
        if (remaining <= 0) {
          break;
        }
        if (seg.length <= remaining) {
          partial.add(seg);
          remaining -= seg.length;
        } else {
          partial.add(Uint8List.sublistView(seg, 0, remaining));
          remaining = 0;
        }
      }
      if (partial.isNotEmpty) {
        await inner.writeSegmentsAt(offset, partial);
      }
    }
    throw InjectedFaultException(
      'Simulated crash after $limit bytes written at offset $offset',
    );
  }

  @override
  Future<void> truncate(int newLength) => inner.truncate(newLength);

  @override
  Future<void> flush() async {
    if (failOnFlush) {
      failOnFlush = false;
      throw const InjectedFaultException('Simulated flush failure');
    }
    await inner.flush();
  }

  @override
  Future<void> atomicReplace(
    Future<void> Function(StorageBackend temp) buildTemp,
  ) => inner.atomicReplace((temp) async {
    await buildTemp(temp);
    if (failBeforeAtomicSwap) {
      failBeforeAtomicSwap = false;
      throw const InjectedFaultException(
        'Simulated crash before atomic compaction swap',
      );
    }
  });

  @override
  Future<void> reopen() => inner.reopen();

  @override
  Future<void> close() => inner.close();
}

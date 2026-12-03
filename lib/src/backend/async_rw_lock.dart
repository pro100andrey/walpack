import 'dart:async';
import 'dart:collection';

/// FIFO, writer-preferring asynchronous reader-writer lock for intra-isolate
/// concurrency.
///
/// Multiple [read] actions run concurrently whenever no [write] is active or
/// queued. A queued [write] blocks subsequent [read] calls until it finishes
/// so writers are never starved by continuous reads.
final class AsyncRwLock {
  var _activeReaders = 0;
  var _activeWriter = false;
  var _waitingWriters = 0;

  final _queue = Queue<_Waiter>();

  /// Returns `true` when no writer is active or waiting, so a pure in-memory
  /// read (such as an LRU cache hit) can proceed immediately without queueing.
  bool get canReadImmediately => !_activeWriter && _waitingWriters == 0;

  /// Runs [action] under a shared reader lock.
  Future<T> read<T>(Future<T> Function() action) async {
    if (_activeWriter || _waitingWriters > 0 || _queue.isNotEmpty) {
      final waiter = _Waiter(isWrite: false);
      _queue.addLast(waiter);
      await waiter.completer.future;
    } else {
      _activeReaders++;
    }
    try {
      return await action();
    } finally {
      _activeReaders--;
      _drainQueue();
    }
  }

  /// Runs [action] under an exclusive writer lock.
  Future<T> write<T>(Future<T> Function() action) async {
    if (_activeWriter || _activeReaders > 0 || _queue.isNotEmpty) {
      _waitingWriters++;
      final waiter = _Waiter(isWrite: true);
      _queue.addLast(waiter);
      await waiter.completer.future;
    } else {
      _activeWriter = true;
    }
    try {
      return await action();
    } finally {
      _activeWriter = false;
      _drainQueue();
    }
  }

  void _drainQueue() {
    while (_queue.isNotEmpty) {
      final next = _queue.first;
      if (next.isWrite) {
        if (_activeWriter || _activeReaders > 0) {
          return;
        }
        _queue.removeFirst();
        _waitingWriters--;
        _activeWriter = true;
        next.completer.complete();
        return;
      }
      if (_activeWriter) {
        return;
      }
      _queue.removeFirst();
      _activeReaders++;
      next.completer.complete();
    }
  }
}

final class _Waiter {
  _Waiter({required this.isWrite});

  final bool isWrite;
  final completer = Completer<void>();
}

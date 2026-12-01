import 'dart:async';

/// Lightweight FIFO asynchronous mutual-exclusion lock for intra-isolate
/// synchronization.
///
/// Zero-cost uncontended fast path: when no other task holds the lock, running
/// starts immediately without extra queue allocations.
final class AsyncMutex {
  Future<void>? _tail;

  /// Executes [action] after all previously queued actions have completed.
  Future<T> synchronized<T>(Future<T> Function() action) {
    final prev = _tail;
    final completer = Completer<void>();
    _tail = completer.future;

    Future<T> run() async {
      if (prev != null) {
        try {
          await prev;
        } on Object {
          // Wait for predecessor to finish regardless of whether it threw.
        }
      }
      try {
        return await action();
      } finally {
        if (identical(_tail, completer.future)) {
          _tail = null;
        }
        completer.complete();
      }
    }

    return run();
  }
}

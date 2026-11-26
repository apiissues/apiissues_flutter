import 'dart:async';

/// Lightweight FIFO asynchronous mutex that serializes critical sections
/// (such as persistent file queue reads/writes) without external dependencies.
class AsyncLock {
  Completer<void>? _current;

  /// Whether a critical section is currently executing.
  bool get isLocked => _current != null;

  /// Executes [action] exclusively, waiting for any prior in-flight operations
  /// to complete in FIFO order.
  Future<T> synchronized<T>(FutureOr<T> Function() action) async {
    while (_current != null) {
      try {
        await _current!.future;
      } catch (_) {
        // Ignore errors from previous critical sections
      }
    }

    final completer = Completer<void>();
    _current = completer;

    try {
      return await action();
    } finally {
      _current = null;
      completer.complete();
    }
  }
}

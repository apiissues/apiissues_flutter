import '../transport/retry_buffer.dart';
import '../utils/async_lock.dart';

/// Injectable storage abstraction for persisting queued API error events across
/// application restarts on Flutter Android, iOS, desktop, web, and pure Dart tests.
///
/// Implementations must never store integration credentials or raw headers.
/// On web (and when no directory is configured), use [InMemoryEventQueueStore].
abstract class EventQueueStore {
  /// Loads all persisted [BufferedErrorEvent] records from storage.
  ///
  /// Must recover gracefully from missing or corrupted files by returning an
  /// empty list rather than throwing into the host application.
  Future<List<BufferedErrorEvent>> loadEvents();

  /// Persists the current list of [BufferedErrorEvent] records atomically.
  Future<void> saveEvents(List<BufferedErrorEvent> events);

  /// Clears all persisted events.
  Future<void> clear();
}

/// Fast in-memory implementation of [EventQueueStore] used as the default when
/// no file path is configured, on Flutter Web, or inside unit tests.
///
/// Events do not survive a full page reload on web.
class InMemoryEventQueueStore implements EventQueueStore {
  InMemoryEventQueueStore([List<BufferedErrorEvent>? initialEvents])
      : _stored = initialEvents != null
            ? List<BufferedErrorEvent>.from(
                initialEvents.map((BufferedErrorEvent e) => e.copy()),
              )
            : <BufferedErrorEvent>[];

  final AsyncLock _lock = AsyncLock();
  List<BufferedErrorEvent> _stored;

  /// Snapshot of stored records for test inspection.
  List<BufferedErrorEvent> get debugSnapshot =>
      List<BufferedErrorEvent>.unmodifiable(_stored);

  @override
  Future<List<BufferedErrorEvent>> loadEvents() {
    return _lock.synchronized(() async {
      return _stored
          .map((BufferedErrorEvent e) => e.copy())
          .toList(growable: false);
    });
  }

  @override
  Future<void> saveEvents(List<BufferedErrorEvent> events) {
    return _lock.synchronized(() async {
      _stored = events
          .map((BufferedErrorEvent e) => e.copy())
          .toList(growable: false);
    });
  }

  @override
  Future<void> clear() {
    return _lock.synchronized(() async {
      _stored = <BufferedErrorEvent>[];
    });
  }
}

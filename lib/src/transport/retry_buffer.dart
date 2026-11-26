import 'dart:async';
import 'dart:collection';

import '../models/api_error_event.dart';
import '../storage/event_queue_store.dart';
import '../utils/async_lock.dart';

/// Record of a queued [ApiErrorEvent] along with its retry metadata.
///
/// Never contains `integrationKey` or authorization credentials.
class BufferedErrorEvent {
  BufferedErrorEvent({
    required this.event,
    this.attempts = 0,
    DateTime? firstQueuedAt,
    DateTime? nextAttemptAt,
  })  : firstQueuedAt = (firstQueuedAt ?? DateTime.now().toUtc()).toUtc(),
        nextAttemptAt = (nextAttemptAt ?? DateTime.now().toUtc()).toUtc();

  /// The immutable telemetry event (preserving its original `event_id` for backend idempotency).
  final ApiErrorEvent event;

  /// Number of delivery attempts performed so far.
  int attempts;

  /// UTC timestamp when the event was first placed into the retry queue.
  final DateTime firstQueuedAt;

  /// UTC timestamp when this event becomes eligible for its next retry attempt.
  DateTime nextAttemptAt;

  /// Returns a deep copy of this record.
  BufferedErrorEvent copy() {
    return BufferedErrorEvent(
      event: event,
      attempts: attempts,
      firstQueuedAt: firstQueuedAt,
      nextAttemptAt: nextAttemptAt,
    );
  }

  /// Serializes this record for persistent offline storage.
  ///
  /// Strictly excludes any integration keys or credentials.
  Map<String, Object?> toJson() {
    return <String, Object?>{
      'event': event.toJson(),
      'attempts': attempts,
      'first_queued_at': firstQueuedAt.toUtc().toIso8601String(),
      'next_attempt_at': nextAttemptAt.toUtc().toIso8601String(),
    };
  }

  /// Deserializes a [BufferedErrorEvent] from persistent storage, returning `null`
  /// if the record is malformed.
  static BufferedErrorEvent? tryFromJson(Map<String, Object?> json) {
    try {
      final rawEvent = json['event'];
      if (rawEvent is! Map) {
        return null;
      }

      final eventMap = rawEvent.map(
        (Object? k, Object? v) => MapEntry(k.toString(), v),
      );
      final parsedEvent = ApiErrorEvent.tryFromJson(eventMap);
      if (parsedEvent == null) {
        return null;
      }

      final rawAttempts = json['attempts'];
      final attempts = rawAttempts is int
          ? rawAttempts
          : (int.tryParse('$rawAttempts') ?? 1);

      final firstQueuedStr = json['first_queued_at']?.toString() ?? '';
      final nextAttemptStr = json['next_attempt_at']?.toString() ?? '';

      final firstQueuedAt =
          DateTime.tryParse(firstQueuedStr)?.toUtc() ?? parsedEvent.timestamp;
      final nextAttemptAt =
          DateTime.tryParse(nextAttemptStr)?.toUtc() ?? DateTime.now().toUtc();

      return BufferedErrorEvent(
        event: parsedEvent,
        attempts: attempts < 0 ? 0 : attempts,
        firstQueuedAt: firstQueuedAt,
        nextAttemptAt: nextAttemptAt,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Concurrency-safe, bounded FIFO queue backed by an [EventQueueStore]
/// (persistent file storage or in-memory storage).
class EventRetryBuffer {
  EventRetryBuffer({
    required this.maxSize,
    required this.maxRetryAttempts,
    this.maxRetention = const Duration(days: 7),
    EventQueueStore? store,
  }) : _store = store ?? InMemoryEventQueueStore();

  /// Maximum number of events held in the queue.
  final int maxSize;

  /// Maximum number of retry attempts per event before dropping it.
  final int maxRetryAttempts;

  /// Maximum age of a queued event before it is pruned as expired.
  ///
  /// The backend backend rejects events older than 30 days (`max_past_age_days = 30`).
  final Duration maxRetention;

  final EventQueueStore _store;
  final AsyncLock _lock = AsyncLock();
  final Queue<BufferedErrorEvent> _queue = Queue<BufferedErrorEvent>();
  bool _initialized = false;

  /// Current number of buffered events in memory.
  int get length => _queue.length;

  /// Whether the buffer currently holds no events.
  bool get isEmpty => _queue.isEmpty;

  /// Returns the earliest `nextAttemptAt` timestamp among queued events, or `null` if empty.
  DateTime? get earliestNextAttemptAt {
    DateTime? earliest;
    for (final item in _queue) {
      if (earliest == null || item.nextAttemptAt.isBefore(earliest)) {
        earliest = item.nextAttemptAt;
      }
    }
    return earliest;
  }

  /// Loads persisted events from the underlying [EventQueueStore] and prunes
  /// expired or exhausted records. Safe to call multiple times.
  Future<void> initialize({DateTime? nowUtc}) {
    return _lock.synchronized(() async {
      if (_initialized) {
        return;
      }
      _initialized = true;

      final referenceNow = (nowUtc ?? DateTime.now().toUtc()).toUtc();
      final persisted = await _store.loadEvents();
      var modified = false;

      for (final item in persisted) {
        if (_isExpiredOrExhausted(item, referenceNow)) {
          modified = true;
          continue;
        }
        if (!_containsEventId(item.event.eventId)) {
          _queue.addLast(item);
        }
      }

      while (_queue.length > maxSize && _queue.isNotEmpty) {
        _queue.removeFirst();
        modified = true;
      }

      if (modified) {
        await _persistUnlocked();
      }
    });
  }

  /// Enqueues an [event] for subsequent retry and persists the updated queue.
  ///
  /// Preserves the original `event.eventId` so that if the server actually
  /// received a prior attempt before a connection drop, the backend deduplicates
  /// it cleanly (`200 OK`, `duplicate_ignored`).
  Future<bool> enqueue(
    ApiErrorEvent event, {
    int currentAttempts = 1,
    DateTime? firstQueuedAt,
    DateTime? nextAttemptAt,
    DateTime? nowUtc,
  }) {
    return _lock.synchronized(() async {
      if (!_initialized) {
        _initialized = true;
        final persisted = await _store.loadEvents();
        for (final item in persisted) {
          if (!_containsEventId(item.event.eventId)) {
            _queue.addLast(item);
          }
        }
      }

      if (maxSize <= 0 || maxRetryAttempts <= 0) {
        return false;
      }

      final referenceNow = (nowUtc ?? DateTime.now().toUtc()).toUtc();
      _pruneExpiredUnlocked(referenceNow);

      if (currentAttempts > maxRetryAttempts) {
        return false;
      }

      final record = BufferedErrorEvent(
        event: event,
        attempts: currentAttempts,
        firstQueuedAt: firstQueuedAt ?? referenceNow,
        nextAttemptAt: nextAttemptAt ?? referenceNow,
      );

      if (_isExpiredOrExhausted(record, referenceNow)) {
        return false;
      }

      // If the same event_id is already in the queue, update its retry metadata in place
      for (final existing in _queue) {
        if (existing.event.eventId == event.eventId) {
          existing.attempts = currentAttempts;
          existing.nextAttemptAt = record.nextAttemptAt;
          await _persistUnlocked();
          return true;
        }
      }

      // Evict oldest event if queue is at capacity to bound memory and disk usage
      while (_queue.length >= maxSize && _queue.isNotEmpty) {
        _queue.removeFirst();
      }

      _queue.addLast(record);
      await _persistUnlocked();
      return true;
    });
  }

  /// Removes and returns all events that are due for retry (`nextAttemptAt <= nowUtc`),
  /// or all events if [ignoreSchedule] is `true`.
  Future<List<BufferedErrorEvent>> takeDueEvents({
    DateTime? nowUtc,
    bool ignoreSchedule = false,
  }) {
    return _lock.synchronized(() async {
      if (!_initialized) {
        _initialized = true;
        final persisted = await _store.loadEvents();
        for (final item in persisted) {
          if (!_containsEventId(item.event.eventId)) {
            _queue.addLast(item);
          }
        }
      }

      final referenceNow = (nowUtc ?? DateTime.now().toUtc()).toUtc();
      final pruned = _pruneExpiredUnlocked(referenceNow);

      final due = <BufferedErrorEvent>[];
      final remaining = Queue<BufferedErrorEvent>();

      for (final item in _queue) {
        if (ignoreSchedule || !item.nextAttemptAt.isAfter(referenceNow)) {
          due.add(item);
        } else {
          remaining.addLast(item);
        }
      }

      if (due.isNotEmpty || pruned) {
        _queue
          ..clear()
          ..addAll(remaining);
        await _persistUnlocked();
      }

      return due;
    });
  }

  /// Removes and returns all currently buffered events in FIFO order.
  Future<List<BufferedErrorEvent>> takeAll({DateTime? nowUtc}) {
    return takeDueEvents(nowUtc: nowUtc, ignoreSchedule: true);
  }

  /// Clears all buffered events from both memory and persistent storage.
  Future<void> clear() {
    return _lock.synchronized(() async {
      _queue.clear();
      await _store.clear();
    });
  }

  bool _containsEventId(String eventId) {
    for (final existing in _queue) {
      if (existing.event.eventId == eventId) {
        return true;
      }
    }
    return false;
  }

  bool _pruneExpiredUnlocked(DateTime referenceNow) {
    if (_queue.isEmpty) {
      return false;
    }
    final beforeCount = _queue.length;
    _queue.removeWhere(
      (BufferedErrorEvent item) => _isExpiredOrExhausted(item, referenceNow),
    );
    return _queue.length != beforeCount;
  }

  bool _isExpiredOrExhausted(BufferedErrorEvent item, DateTime referenceNow) {
    if (item.attempts > maxRetryAttempts) {
      return true;
    }
    final ageSinceOccurred = referenceNow.difference(item.event.timestamp);
    final ageSinceQueued = referenceNow.difference(item.firstQueuedAt);
    if (ageSinceOccurred > maxRetention || ageSinceQueued > maxRetention) {
      return true;
    }
    // Also enforce the backend hard limit of 30 days
    if (ageSinceOccurred > const Duration(days: 30)) {
      return true;
    }
    return false;
  }

  Future<void> _persistUnlocked() async {
    await _store.saveEvents(_queue.toList(growable: false));
  }
}

import '../transport/retry_buffer.dart';
import 'event_queue_store.dart';

/// Web / non-`dart:io` stand-in for [FileEventQueueStore].
///
/// File persistence is unavailable without `dart:io`, so this implementation
/// stores events in memory for the current session only.
class FileEventQueueStore implements EventQueueStore {
  FileEventQueueStore({
    required this.filePath,
    this.onStorageWarning,
  }) : _memory = InMemoryEventQueueStore() {
    onStorageWarning?.call(
      'FileEventQueueStore is unavailable on this platform; using in-memory queue at $filePath.',
    );
  }

  /// Creates an in-memory-backed store (web-safe fallback).
  factory FileEventQueueStore.inDirectory(
    String directoryPath, {
    String fileName = 'api_alert_event_queue_v1.json',
    void Function(String message, {Object? error})? onStorageWarning,
  }) {
    final cleanDir = directoryPath.trim().replaceAll(RegExp(r'[/\\]+$'), '');
    return FileEventQueueStore(
      filePath: '$cleanDir/$fileName',
      onStorageWarning: onStorageWarning,
    );
  }

  /// Logical path retained for diagnostics only (not written on web).
  final String filePath;

  /// Optional diagnostic callback.
  final void Function(String message, {Object? error})? onStorageWarning;

  final InMemoryEventQueueStore _memory;

  @override
  Future<List<BufferedErrorEvent>> loadEvents() => _memory.loadEvents();

  @override
  Future<void> saveEvents(List<BufferedErrorEvent> events) =>
      _memory.saveEvents(events);

  @override
  Future<void> clear() => _memory.clear();
}

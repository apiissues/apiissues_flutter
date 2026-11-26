import 'dart:convert';
import 'dart:io';

import '../transport/retry_buffer.dart';
import '../utils/async_lock.dart';
import 'event_queue_store.dart';

/// Persistent file-backed implementation of [EventQueueStore] for platforms
/// that support `dart:io` (Flutter Android, iOS, desktop, and Dart VM).
///
/// Features:
/// - Concurrency-safe serialized I/O via [AsyncLock].
/// - Atomic write-then-rename (`*.tmp` -> target file) to prevent half-written
///   JSON files if the OS terminates the app mid-write.
/// - Automatic corruption recovery: malformed entries or corrupted files are
///   discarded safely without crashing the host application.
/// - Zero credential persistence: only sanitized [BufferedErrorEvent] records
///   are written to disk.
class FileEventQueueStore implements EventQueueStore {
  FileEventQueueStore({
    required this.filePath,
    this.onStorageWarning,
  });

  /// Creates a [FileEventQueueStore] inside [directoryPath] using the standard
  /// queue filename (`api_alert_event_queue_v1.json`).
  factory FileEventQueueStore.inDirectory(
    String directoryPath, {
    String fileName = 'api_alert_event_queue_v1.json',
    void Function(String message, {Object? error})? onStorageWarning,
  }) {
    final cleanDir = directoryPath.trim().replaceAll(RegExp(r'[/\\]+$'), '');
    final separator = Platform.pathSeparator;
    return FileEventQueueStore(
      filePath: '$cleanDir$separator$fileName',
      onStorageWarning: onStorageWarning,
    );
  }

  /// Absolute path to the JSON queue file on disk.
  final String filePath;

  /// Optional diagnostic callback invoked when recovering from corrupted files
  /// or I/O errors.
  final void Function(String message, {Object? error})? onStorageWarning;

  final AsyncLock _ioLock = AsyncLock();

  @override
  Future<List<BufferedErrorEvent>> loadEvents() {
    return _ioLock.synchronized(() async {
      try {
        final file = File(filePath);
        if (!await file.exists()) {
          return const <BufferedErrorEvent>[];
        }

        final rawContent = await file.readAsString();
        if (rawContent.trim().isEmpty) {
          return const <BufferedErrorEvent>[];
        }

        final dynamic decoded = jsonDecode(rawContent);
        if (decoded is! Map) {
          await _recoverCorruptedFile(file, 'Root JSON value is not an object.');
          return const <BufferedErrorEvent>[];
        }

        final dynamic rawEvents = decoded['events'];
        if (rawEvents is! List) {
          await _recoverCorruptedFile(file, 'Missing or invalid "events" list.');
          return const <BufferedErrorEvent>[];
        }

        final restored = <BufferedErrorEvent>[];
        for (final item in rawEvents) {
          if (item is Map) {
            final map = item.map(
              (Object? k, Object? v) => MapEntry(k.toString(), v),
            );
            final parsed = BufferedErrorEvent.tryFromJson(map);
            if (parsed != null) {
              restored.add(parsed);
            }
          }
        }
        return restored;
      } catch (error) {
        onStorageWarning?.call(
          'Failed to read persistent queue file at $filePath; recovering with empty queue.',
          error: error,
        );
        try {
          final file = File(filePath);
          if (await file.exists()) {
            await _recoverCorruptedFile(file, error.toString());
          }
        } catch (_) {
          // Ignore cleanup errors
        }
        return const <BufferedErrorEvent>[];
      }
    });
  }

  @override
  Future<void> saveEvents(List<BufferedErrorEvent> events) {
    return _ioLock.synchronized(() async {
      try {
        final file = File(filePath);
        final parentDir = file.parent;
        if (!await parentDir.exists()) {
          await parentDir.create(recursive: true);
        }

        final envelope = <String, Object?>{
          'schema_version': 1,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
          'events': events
              .map((BufferedErrorEvent e) => e.toJson())
              .toList(growable: false),
        };

        final serialized = jsonEncode(envelope);
        final tempFile = File('$filePath.tmp');
        await tempFile.writeAsString(serialized, flush: true);

        try {
          await tempFile.rename(filePath);
        } on FileSystemException {
          // Fallback on platforms/filesystems where rename over existing file fails
          await file.writeAsString(serialized, flush: true);
          if (await tempFile.exists()) {
            await tempFile.delete();
          }
        }
      } catch (error) {
        onStorageWarning?.call(
          'Failed to persist offline event queue to $filePath',
          error: error,
        );
      }
    });
  }

  @override
  Future<void> clear() {
    return _ioLock.synchronized(() async {
      try {
        final file = File(filePath);
        if (await file.exists()) {
          await file.delete();
        }
        final tempFile = File('$filePath.tmp');
        if (await tempFile.exists()) {
          await tempFile.delete();
        }
      } catch (error) {
        onStorageWarning?.call(
          'Failed to delete persistent queue file at $filePath',
          error: error,
        );
      }
    });
  }

  Future<void> _recoverCorruptedFile(File file, String reason) async {
    onStorageWarning?.call(
      'Recovering corrupted persistent queue file ($filePath): $reason',
    );
    try {
      await file.delete();
    } catch (_) {
      // Ignore deletion failure
    }
  }
}

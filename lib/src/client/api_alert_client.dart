import 'dart:async';
import 'dart:math';

import 'package:http/http.dart' as http;

import '../config/api_alert_config.dart';
import '../models/api_alert_platform.dart';
import '../models/api_alert_response.dart';
import '../models/api_error_event.dart';
import '../models/api_error_type.dart';
import '../security/payload_sanitizer.dart';
import '../storage/event_queue_store.dart';
import '../storage/file_event_queue_store.dart';
import '../transport/api_alert_transport.dart';
import '../transport/retry_buffer.dart';
import '../transport/retry_scheduler.dart';
import '../utils/async_lock.dart';

/// Primary entry point for the `apiissues` SDK.
///
/// Can be initialized once at application startup via [ApiAlert.initialize]
/// and accessed globally through [ApiAlert.instance], or instantiated directly
/// via [ApiAlert.custom] when managing multiple environments or unit tests.
class ApiAlert {
  /// Creates an isolated [ApiAlert] client instance with the given [config].
  factory ApiAlert.custom({
    required ApiAlertConfig config,
    http.Client? transportHttpClient,
    Random? retryRandom,
  }) {
    final resolvedStore = config.queueStore ??
        ((config.persistenceDirectoryPath != null &&
                config.persistenceDirectoryPath!.isNotEmpty)
            ? FileEventQueueStore.inDirectory(
                config.persistenceDirectoryPath!,
                onStorageWarning: config.onDebugLog,
              )
            : InMemoryEventQueueStore());

    final scheduler = RetryScheduler(
      initialDelay: config.initialRetryDelay,
      maxDelay: config.maxRetryDelay,
      jitterFactor: config.retryJitterFactor,
      random: retryRandom,
    );

    final client = ApiAlert._(
      config: config,
      transport: ApiAlertTransport(
        config: config,
        httpClient: transportHttpClient,
      ),
      retryBuffer: EventRetryBuffer(
        maxSize: config.maxQueueSize,
        maxRetryAttempts: config.maxRetryAttempts,
        maxRetention: config.maxEventRetention,
        store: resolvedStore,
      ),
      retryScheduler: scheduler,
    );

    unawaited(client._initializePersistentQueueOnStartup());
    return client;
  }

  ApiAlert._({
    required this.config,
    required ApiAlertTransport transport,
    required EventRetryBuffer retryBuffer,
    required RetryScheduler retryScheduler,
  })  : _transport = transport,
        _retryBuffer = retryBuffer,
        _retryScheduler = retryScheduler,
        _runtimeEnabled = config.enabled;

  static ApiAlert? _instance;

  /// Initializes the global [ApiAlert] singleton.
  ///
  /// If a previous singleton instance exists, it is safely disposed before the
  /// new instance is activated.
  static ApiAlert initialize({
    String baseUrl = ApiAlertConfig.defaultBaseUrl,
    required String appId,
    required String integrationKey,
    ApiAlertPlatform? platform,
    String? language,
    String? appVersion,
    bool enabled = true,
    bool allowInsecureHttp = false,
    Duration timeout = const Duration(seconds: 5),
    bool reportClientErrors = false,
    bool reportServerErrors = true,
    bool reportRateLimitErrors = true,
    bool reportNetworkAndTimeoutErrors = true,
    bool reportCancelledRequests = false,
    Set<int> includedStatusCodes = const <int>{},
    Set<int> ignoredStatusCodes = const <int>{},
    List<RegExp> ignoredEndpointPatterns = const <RegExp>[],
    List<EndpointTemplateRule> endpointTemplates =
        const <EndpointTemplateRule>[],
    bool normalizeDynamicPathSegments = true,
    bool includeSanitizedResponseBody = false,
    int maxQueueSize = 100,
    int maxRetryAttempts = 3,
    Duration initialRetryDelay = const Duration(seconds: 2),
    Duration maxRetryDelay = const Duration(minutes: 5),
    double retryJitterFactor = 0.25,
    Duration maxEventRetention = const Duration(days: 7),
    bool autoScheduleRetries = true,
    String? persistenceDirectoryPath,
    EventQueueStore? queueStore,
    String Function(String)? customMessageScrubber,
    ApiAlertDebugLogCallback? onDebugLog,
    http.Client? transportHttpClient,
    Random? retryRandom,
  }) {
    _instance?.dispose();

    final config = ApiAlertConfig(
      baseUrl: baseUrl,
      appId: appId,
      integrationKey: integrationKey,
      platform: platform,
      language: language,
      appVersion: appVersion,
      enabled: enabled,
      allowInsecureHttp: allowInsecureHttp,
      timeout: timeout,
      reportClientErrors: reportClientErrors,
      reportServerErrors: reportServerErrors,
      reportRateLimitErrors: reportRateLimitErrors,
      reportNetworkAndTimeoutErrors: reportNetworkAndTimeoutErrors,
      reportCancelledRequests: reportCancelledRequests,
      includedStatusCodes: includedStatusCodes,
      ignoredStatusCodes: ignoredStatusCodes,
      ignoredEndpointPatterns: ignoredEndpointPatterns,
      endpointTemplates: endpointTemplates,
      normalizeDynamicPathSegments: normalizeDynamicPathSegments,
      includeSanitizedResponseBody: includeSanitizedResponseBody,
      maxQueueSize: maxQueueSize,
      maxRetryAttempts: maxRetryAttempts,
      initialRetryDelay: initialRetryDelay,
      maxRetryDelay: maxRetryDelay,
      retryJitterFactor: retryJitterFactor,
      maxEventRetention: maxEventRetention,
      autoScheduleRetries: autoScheduleRetries,
      persistenceDirectoryPath: persistenceDirectoryPath,
      queueStore: queueStore,
      customMessageScrubber: customMessageScrubber,
      onDebugLog: onDebugLog,
    );

    final client = ApiAlert.custom(
      config: config,
      transportHttpClient: transportHttpClient,
      retryRandom: retryRandom,
    );
    _instance = client;
    return client;
  }

  /// Returns `true` if [ApiAlert.initialize] has been called and not disposed.
  static bool get isInitialized => _instance != null;

  /// Returns the active global [ApiAlert] instance.
  ///
  /// Throws a [StateError] if [ApiAlert.initialize] has not been called yet.
  static ApiAlert get instance {
    final current = _instance;
    if (current == null) {
      throw StateError(
        'ApiAlert.instance accessed before ApiAlert.initialize(...) was called.',
      );
    }
    return current;
  }

  /// Returns the active global [ApiAlert] instance, or `null` if not initialized.
  static ApiAlert? get maybeInstance => _instance;

  /// Immutable configuration for this client.
  final ApiAlertConfig config;

  final ApiAlertTransport _transport;
  final EventRetryBuffer _retryBuffer;
  final RetryScheduler _retryScheduler;
  final AsyncLock _flushLock = AsyncLock();

  Future<void>? _startupInitFuture;
  Timer? _scheduledRetryTimer;
  bool _runtimeEnabled;
  bool _isDisposed = false;

  /// Whether error reporting is currently active (`!isDisposed && _runtimeEnabled`).
  bool get isEnabled => !_isDisposed && _runtimeEnabled;

  /// Whether [dispose] has been called on this instance.
  bool get isDisposed => _isDisposed;

  /// Dynamically enables or disables error reporting at runtime.
  ///
  /// When disabled, new error events are ignored and any active retry timer is
  /// paused. When re-enabled, any buffered offline events are scheduled for delivery.
  void setEnabled(bool enabled) {
    if (_isDisposed) {
      return;
    }
    _runtimeEnabled = enabled;
    if (!enabled) {
      _cancelScheduledTimer();
    } else if (!_retryBuffer.isEmpty && config.autoScheduleRetries) {
      _scheduleNextRetryTimer();
    }
  }

  /// Number of events currently queued in the retry buffer.
  int get pendingRetryCount => _retryBuffer.length;

  /// Waits for persistent storage initialization to complete.
  Future<void> ensureInitialized() async {
    try {
      await (_startupInitFuture ?? _retryBuffer.initialize());
    } catch (error) {
      config.onDebugLog?.call(
        'Error during ApiAlert persistent queue initialization',
        error: error,
      );
    }
  }

  Future<void> _initializePersistentQueueOnStartup() {
    final future = () async {
      try {
        await _retryBuffer.initialize();
        if (_isDisposed || !_runtimeEnabled) {
          return;
        }
        if (!_retryBuffer.isEmpty) {
          if (config.autoScheduleRetries) {
            await flushPendingEvents(ignoreSchedule: false);
            _scheduleNextRetryTimer();
          }
        }
      } catch (error) {
        config.onDebugLog?.call(
          'Startup persistent queue restore failed safely',
          error: error,
        );
      }
    }();
    _startupInitFuture = future;
    return future;
  }

  /// Notifies the SDK that network connectivity has returned or the app has
  /// resumed to the foreground, triggering an immediate single-flight flush of
  /// buffered offline events.
  Future<int> onConnectivityRestored() {
    return flushPendingEvents(ignoreSchedule: true);
  }

  /// Reports an API failure to the centralized apiissues.com backend.
  ///
  /// Safe to call in fire-and-forget mode (`unawaited(ApiAlert.instance.reportFailure(...))`)
  /// or `await`ed directly. Never throws an unhandled exception into the host app.
  Future<ApiAlertReportResult> reportFailure({
    required String endpoint,
    required String method,
    int? statusCode,
    String? errorType,
    required String errorMessage,
    int? durationMs,
    DateTime? timestamp,
    String? eventId,
  }) async {
    try {
      if (!isEnabled) {
        return const ApiAlertReportResult(
          status: ApiAlertDeliveryStatus.skippedDisabled,
          message: 'apiissues.com SDK is disabled or disposed.',
        );
      }

      // 1. Prevent recursive self-reporting loops before endpoint normalization
      if (PayloadSanitizer.isSelfReportingEndpoint(
        endpoint,
        reportingBaseUrl: config.baseUrl,
      )) {
        config.onDebugLog?.call(
          'Skipped self-reporting endpoint to prevent recursive loop: $endpoint',
        );
        return const ApiAlertReportResult(
          status: ApiAlertDeliveryStatus.skippedSelfReport,
          message: 'Self-reporting of the ingestion endpoint is blocked.',
        );
      }

      // Query-stripped raw path used for ignore pattern matching
      final rawSanitizedPath = PayloadSanitizer.sanitizeEndpoint(
        endpoint,
        endpointTemplates: config.endpointTemplates,
        normalizeDynamicSegments: false,
      );

      // 2. Check custom ignored endpoint patterns
      if (config.isEndpointIgnored(rawSanitizedPath)) {
        return const ApiAlertReportResult(
          status: ApiAlertDeliveryStatus.skippedIgnoredEndpoint,
          message: 'Endpoint matched an ignored pattern.',
        );
      }

      // 3. Check status code filtering when statusCode is provided
      if (statusCode != null && !config.shouldReportStatusCode(statusCode)) {
        return const ApiAlertReportResult(
          status: ApiAlertDeliveryStatus.skippedStatusCode,
          message: 'HTTP status code is excluded from error reporting.',
        );
      }

      final normalizedEndpoint = PayloadSanitizer.sanitizeEndpoint(
        endpoint,
        endpointTemplates: config.endpointTemplates,
        normalizeDynamicSegments: config.normalizeDynamicPathSegments,
      );

      if (config.isEndpointIgnored(normalizedEndpoint)) {
        return const ApiAlertReportResult(
          status: ApiAlertDeliveryStatus.skippedIgnoredEndpoint,
          message: 'Endpoint matched an ignored pattern.',
        );
      }

      final resolvedErrorType = (errorType != null && errorType.trim().isNotEmpty)
          ? errorType
          : ApiErrorType.fromStatusCode(statusCode).code;

      final scrubbedMessage = PayloadSanitizer.sanitizeErrorMessage(
        errorMessage,
        customScrubber: config.customMessageScrubber,
      );

      final event = ApiErrorEvent(
        appId: config.appId,
        eventId: eventId,
        endpoint: normalizedEndpoint,
        method: method,
        statusCode: statusCode,
        errorType: resolvedErrorType,
        errorMessage: scrubbedMessage,
        platform: config.platform,
        language: config.language,
        appVersion: config.appVersion,
        durationMs: durationMs,
        timestamp: timestamp,
        endpointTemplates: config.endpointTemplates,
        normalizeDynamicSegments: false,
      );

      return await sendErrorEvent(event);
    } catch (unexpectedError) {
      config.onDebugLog?.call(
        'Unexpected error inside ApiAlert.reportFailure',
        error: unexpectedError,
      );
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.transportFailed,
        message: PayloadSanitizer.sanitizeErrorMessage(
          unexpectedError.toString(),
        ),
      );
    }
  }

  /// Convenience helper to report an exception thrown during an HTTP call.
  Future<ApiAlertReportResult> reportException({
    required String endpoint,
    required String method,
    required Object error,
    int? statusCode,
    int? durationMs,
    DateTime? timestamp,
  }) {
    if (!config.reportNetworkAndTimeoutErrors && statusCode == null) {
      return Future<ApiAlertReportResult>.value(
        const ApiAlertReportResult(
          status: ApiAlertDeliveryStatus.skippedDisabled,
          message: 'Network and timeout error reporting is disabled.',
        ),
      );
    }

    final classifiedType = statusCode != null
        ? ApiErrorType.fromStatusCode(statusCode)
        : ApiErrorType.fromException(error);

    return reportFailure(
      endpoint: endpoint,
      method: method,
      statusCode: statusCode,
      errorType: classifiedType.code,
      errorMessage: error.toString(),
      durationMs: durationMs,
      timestamp: timestamp,
    );
  }

  /// Sends a pre-constructed [ApiErrorEvent] and manages persistent retry buffering.
  Future<ApiAlertReportResult> sendErrorEvent(ApiErrorEvent event) async {
    await ensureInitialized();

    if (!isEnabled) {
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.skippedDisabled,
        eventId: event.eventId,
        message: 'apiissues.com SDK is disabled or disposed.',
      );
    }

    if (PayloadSanitizer.isSelfReportingEndpoint(
      event.endpoint,
      reportingBaseUrl: config.baseUrl,
    )) {
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.skippedSelfReport,
        eventId: event.eventId,
        message: 'Self-reporting of the ingestion endpoint is blocked.',
      );
    }

    final result = await _transport.sendEvent(event);

    if (_isDisposed) {
      return result;
    }

    if (result.isDelivered) {
      // Opportunistically flush any due buffered events on successful network connectivity
      if (!_retryBuffer.isEmpty && !_flushLock.isLocked) {
        unawaited(flushPendingEvents(ignoreSchedule: false));
      }
      return result;
    }

    if (result.isRetryable) {
      final nowUtc = DateTime.now().toUtc();
      final nextDelay = _retryScheduler.computeNextDelay(
        attempt: 1,
        serverRetryAfterSeconds: result.retryAfterSeconds,
      );
      final nextAttemptAt = nowUtc.add(nextDelay);

      final buffered = await _retryBuffer.enqueue(
        event,
        currentAttempts: 1,
        firstQueuedAt: nowUtc,
        nextAttemptAt: nextAttemptAt,
        nowUtc: nowUtc,
      );

      if (buffered) {
        if (config.autoScheduleRetries) {
          _scheduleNextRetryTimer();
        }
        return ApiAlertReportResult(
          status: ApiAlertDeliveryStatus.bufferedForRetry,
          eventId: event.eventId,
          httpStatusCode: result.httpStatusCode,
          serverErrorCode: result.serverErrorCode,
          message:
              'Event buffered in persistent queue for retry (${_retryBuffer.length} pending, next retry in ${nextDelay.inMilliseconds}ms).',
          retryAfterSeconds: result.retryAfterSeconds,
        );
      }
    }

    return result;
  }

  /// Attempts to flush events currently held in the retry buffer.
  ///
  /// Uses an [AsyncLock] so concurrent callers never execute overlapping flushes.
  /// When [ignoreSchedule] is `true` (default for manual calls and connectivity
  /// recovery), all queued events are attempted immediately regardless of their
  /// scheduled backoff timestamp.
  Future<int> flushPendingEvents({bool ignoreSchedule = true}) async {
    await ensureInitialized();

    if (!isEnabled || _retryBuffer.isEmpty) {
      return 0;
    }

    return _flushLock.synchronized(() async {
      if (!isEnabled || _retryBuffer.isEmpty) {
        return 0;
      }

      _cancelScheduledTimer();
      var deliveredCount = 0;

      try {
        final nowUtc = DateTime.now().toUtc();
        final dueItems = await _retryBuffer.takeDueEvents(
          nowUtc: nowUtc,
          ignoreSchedule: ignoreSchedule,
        );

        for (final item in dueItems) {
          if (!isEnabled) {
            // Re-enqueue remaining items untouched if disabled/disposed mid-flush
            await _retryBuffer.enqueue(
              item.event,
              currentAttempts: item.attempts,
              firstQueuedAt: item.firstQueuedAt,
              nextAttemptAt: item.nextAttemptAt,
            );
            continue;
          }

          final result = await _transport.sendEvent(item.event);
          if (result.isDelivered) {
            deliveredCount++;
          } else if (result.isRetryable) {
            final nextAttemptNumber = item.attempts + 1;
            if (nextAttemptNumber <= config.maxRetryAttempts) {
              final nextDelay = _retryScheduler.computeNextDelay(
                attempt: nextAttemptNumber,
                serverRetryAfterSeconds: result.retryAfterSeconds,
              );
              final retryAt = DateTime.now().toUtc().add(nextDelay);
              await _retryBuffer.enqueue(
                item.event,
                currentAttempts: nextAttemptNumber,
                firstQueuedAt: item.firstQueuedAt,
                nextAttemptAt: retryAt,
              );
            } else {
              config.onDebugLog?.call(
                'Dropped event ${item.event.eventId} after exhausting ${config.maxRetryAttempts} retry attempts.',
              );
            }
          } else {
            // Permanent non-retryable failure (400, 401, 403, 404, 422): discard immediately
            config.onDebugLog?.call(
              'Discarded non-retryable queued event ${item.event.eventId} (${result.status.name}).',
            );
          }
        }
      } catch (error) {
        config.onDebugLog?.call(
          'Error while flushing buffered apiissues.com events',
          error: error,
        );
      } finally {
        if (isEnabled && !_retryBuffer.isEmpty && config.autoScheduleRetries) {
          _scheduleNextRetryTimer();
        }
      }

      return deliveredCount;
    });
  }

  void _scheduleNextRetryTimer() {
    _cancelScheduledTimer();
    if (!isEnabled || !config.autoScheduleRetries || _retryBuffer.isEmpty) {
      return;
    }

    final earliest = _retryBuffer.earliestNextAttemptAt;
    if (earliest == null) {
      return;
    }

    final nowUtc = DateTime.now().toUtc();
    final rawDiff = earliest.difference(nowUtc);
    final delay = rawDiff.isNegative
        ? const Duration(milliseconds: 50)
        : rawDiff;

    _scheduledRetryTimer = Timer(delay, () {
      _scheduledRetryTimer = null;
      if (isEnabled && !_retryBuffer.isEmpty) {
        unawaited(flushPendingEvents(ignoreSchedule: false));
      }
    });
  }

  void _cancelScheduledTimer() {
    _scheduledRetryTimer?.cancel();
    _scheduledRetryTimer = null;
  }

  /// Disposes the client, cancels any pending retry timer, and closes the
  /// internal HTTP transport.
  ///
  /// Note: Persisted offline events on disk are intentionally preserved across
  /// app shutdown so they can be delivered on the next app launch. Call
  /// [clearPendingEvents] before [dispose] if you wish to wipe persisted events.
  void dispose() {
    _isDisposed = true;
    _runtimeEnabled = false;
    _cancelScheduledTimer();
    _transport.close();
    if (identical(_instance, this)) {
      _instance = null;
    }
  }

  /// Clears all pending events from both memory and persistent storage.
  Future<void> clearPendingEvents() async {
    _cancelScheduledTimer();
    await _retryBuffer.clear();
  }
}

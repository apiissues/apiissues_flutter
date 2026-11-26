import 'package:meta/meta.dart';

import '../config/api_alert_config.dart';
import '../security/payload_sanitizer.dart';
import '../utils/event_id_generator.dart';
import 'api_alert_platform.dart';

/// Immutable representation of a single API failure telemetry event matching
/// the `POST /api/v1/events/errors` contract in the Express backend.
@immutable
class ApiErrorEvent {
  /// Creates a sanitized, validated [ApiErrorEvent].
  factory ApiErrorEvent({
    required String appId,
    String? eventId,
    required String endpoint,
    required String method,
    int? statusCode,
    required String errorType,
    required String errorMessage,
    ApiAlertPlatform platform = ApiAlertPlatform.flutter,
    String? language,
    String? appVersion,
    int? durationMs,
    DateTime? timestamp,
    List<EndpointTemplateRule> endpointTemplates = const <EndpointTemplateRule>[],
    bool normalizeDynamicSegments = true,
  }) {
    final normalizedMethod = PayloadSanitizer.normalizeHttpMethod(method);
    final sanitizedEndpoint = PayloadSanitizer.sanitizeEndpoint(
      endpoint,
      endpointTemplates: endpointTemplates,
      normalizeDynamicSegments: normalizeDynamicSegments,
    );
    final sanitizedErrorType = PayloadSanitizer.sanitizeErrorType(errorType);
    final sanitizedMessage = PayloadSanitizer.sanitizeErrorMessage(errorMessage);
    final sanitizedLanguage = PayloadSanitizer.sanitizeLanguage(language);
    final sanitizedVersion = PayloadSanitizer.sanitizeAppVersion(appVersion);
    final sanitizedDuration = PayloadSanitizer.sanitizeDurationMs(durationMs);
    final validStatusCode = PayloadSanitizer.sanitizeStatusCode(statusCode);
    final resolvedEventId = (eventId != null &&
            EventIdGenerator.isValidEventId(eventId.trim()))
        ? eventId.trim()
        : EventIdGenerator.generate();

    final utcTimestamp = (timestamp ?? DateTime.now().toUtc()).toUtc();

    return ApiErrorEvent._internal(
      appId: appId.trim(),
      eventId: resolvedEventId,
      endpoint: sanitizedEndpoint,
      method: normalizedMethod,
      statusCode: validStatusCode,
      errorType: sanitizedErrorType,
      errorMessage: sanitizedMessage,
      platform: platform,
      language: sanitizedLanguage,
      appVersion: sanitizedVersion,
      durationMs: sanitizedDuration,
      timestamp: utcTimestamp,
    );
  }

  const ApiErrorEvent._internal({
    required this.appId,
    required this.eventId,
    required this.endpoint,
    required this.method,
    required this.statusCode,
    required this.errorType,
    required this.errorMessage,
    required this.platform,
    required this.language,
    required this.appVersion,
    required this.durationMs,
    required this.timestamp,
  });

  /// Deserializes a persisted [ApiErrorEvent] from JSON storage, returning
  /// `null` if required fields (`app_id`, `event_id`, `endpoint`, `timestamp`)
  /// are missing or malformed.
  ///
  /// Preserves the exact original `event_id` and `timestamp` across restarts.
  static ApiErrorEvent? tryFromJson(Map<String, Object?> json) {
    try {
      final rawAppId = json['app_id']?.toString().trim() ?? '';
      final rawEventId = json['event_id']?.toString().trim() ?? '';
      final rawEndpoint = json['endpoint']?.toString().trim() ?? '';
      final rawMethod = json['method']?.toString().trim() ?? 'GET';
      final rawErrorType =
          json['error_type']?.toString().trim() ?? 'UNKNOWN_ERROR';
      final rawErrorMessage =
          json['error_message']?.toString().trim() ?? 'Unknown API error';
      final rawPlatform = json['platform']?.toString();
      final rawLanguage = json['language']?.toString();
      final rawAppVersion = json['app_version']?.toString();
      final rawTimestamp = json['timestamp']?.toString().trim() ?? '';

      if (!ApiAlertConfig.appIdPattern.hasMatch(rawAppId) ||
          !EventIdGenerator.isValidEventId(rawEventId) ||
          rawEndpoint.isEmpty ||
          rawTimestamp.isEmpty) {
        return null;
      }

      final parsedTimestamp = DateTime.tryParse(rawTimestamp)?.toUtc();
      if (parsedTimestamp == null) {
        return null;
      }

      final statusRaw = json['status_code'];
      final statusCode = statusRaw is int
          ? statusRaw
          : (statusRaw != null ? int.tryParse(statusRaw.toString()) : null);

      final durationRaw = json['duration_ms'];
      final durationMs = durationRaw is int
          ? durationRaw
          : (durationRaw != null ? int.tryParse(durationRaw.toString()) : null);

      return ApiErrorEvent._internal(
        appId: rawAppId,
        eventId: rawEventId,
        endpoint: PayloadSanitizer.sanitizeEndpoint(
          rawEndpoint,
          normalizeDynamicSegments: false,
        ),
        method: PayloadSanitizer.normalizeHttpMethod(rawMethod),
        statusCode: PayloadSanitizer.sanitizeStatusCode(statusCode),
        errorType: PayloadSanitizer.sanitizeErrorType(rawErrorType),
        errorMessage: PayloadSanitizer.sanitizeErrorMessage(rawErrorMessage),
        platform: ApiAlertPlatform.fromString(rawPlatform),
        language: PayloadSanitizer.sanitizeLanguage(rawLanguage),
        appVersion: PayloadSanitizer.sanitizeAppVersion(rawAppVersion),
        durationMs: PayloadSanitizer.sanitizeDurationMs(durationMs),
        timestamp: parsedTimestamp,
      );
    } catch (_) {
      return null;
    }
  }

  /// Registered application identifier (`app_...`).
  final String appId;

  /// Unique idempotency key (`evt_...`, 8..64 chars).
  final String eventId;

  /// Normalized API path without query strings (e.g. `/api/v1/orders/checkout`).
  final String endpoint;

  /// Uppercase HTTP verb (`GET`, `POST`, `PUT`, `PATCH`, `DELETE`, `HEAD`, `OPTIONS`).
  final String method;

  /// HTTP response status code (`100..599`), or `null` for network/timeout errors.
  final int? statusCode;

  /// Standardized error classification (e.g. `SERVER_ERROR`, `TIMEOUT`, `NETWORK_ERROR`).
  final String errorType;

  /// Sanitized error message with tokens, JWTs, and emails redacted (max 2000 chars).
  final String errorMessage;

  /// Client platform (`flutter`, `android`, `ios`, or `web`).
  final ApiAlertPlatform platform;

  /// BCP-47 language tag (e.g. `en`, `en-US`, `ur-PK`).
  final String language;

  /// Optional application version string (e.g. `2.4.1+18`, max 48 chars).
  final String? appVersion;

  /// Optional request duration in milliseconds (`0..600000`).
  final int? durationMs;

  /// UTC timestamp when the failure occurred on the device.
  final DateTime timestamp;

  /// Converts the event into the JSON map expected by backend ingestion.
  ///
  /// Required keys are always present. Optional keys (`status_code`,
  /// `app_version`, `duration_ms`) are omitted when null.
  Map<String, Object?> toJson() {
    final payload = <String, Object?>{
      'app_id': appId,
      'event_id': eventId,
      'endpoint': endpoint,
      'method': method,
      'error_type': errorType,
      'error_message': errorMessage,
      'platform': platform.wireValue,
      'language': language,
      'timestamp': PayloadSanitizer.formatUtcTimestamp(timestamp),
    };

    if (statusCode != null) {
      payload['status_code'] = statusCode;
    }
    if (appVersion != null) {
      payload['app_version'] = appVersion;
    }
    if (durationMs != null) {
      payload['duration_ms'] = durationMs;
    }

    return payload;
  }

  /// Creates a copy of this event with updated fields.
  ApiErrorEvent copyWith({
    String? appId,
    String? eventId,
    String? endpoint,
    String? method,
    int? statusCode,
    String? errorType,
    String? errorMessage,
    ApiAlertPlatform? platform,
    String? language,
    String? appVersion,
    int? durationMs,
    DateTime? timestamp,
  }) {
    return ApiErrorEvent(
      appId: appId ?? this.appId,
      eventId: eventId ?? this.eventId,
      endpoint: endpoint ?? this.endpoint,
      method: method ?? this.method,
      statusCode: statusCode ?? this.statusCode,
      errorType: errorType ?? this.errorType,
      errorMessage: errorMessage ?? this.errorMessage,
      platform: platform ?? this.platform,
      language: language ?? this.language,
      appVersion: appVersion ?? this.appVersion,
      durationMs: durationMs ?? this.durationMs,
      timestamp: timestamp ?? this.timestamp,
      normalizeDynamicSegments: false,
    );
  }

  @override
  String toString() {
    return 'ApiErrorEvent(eventId: $eventId, appId: $appId, '
        'method: $method, endpoint: $endpoint, statusCode: $statusCode, '
        'errorType: $errorType, language: $language, durationMs: $durationMs)';
  }
}

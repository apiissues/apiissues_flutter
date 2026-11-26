import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../config/api_alert_config.dart';
import '../models/api_alert_response.dart';
import '../models/api_error_event.dart';
import '../security/payload_sanitizer.dart';
import 'retry_scheduler.dart';

/// Low-level HTTP transport dedicated to sending [ApiErrorEvent] payloads to
/// the apiissues.com Express ingestion endpoint (`POST /api/v1/events/errors`).
///
/// Uses an isolated `http.Client` so its own telemetry requests are never
/// intercepted by the host app's `ApiAlertHttpClient` or `ApiAlertDioInterceptor`.
class ApiAlertTransport {
  ApiAlertTransport({
    required this.config,
    http.Client? httpClient,
  })  : _httpClient = httpClient ?? http.Client(),
        _ownsClient = httpClient == null;

  /// Active SDK configuration.
  final ApiAlertConfig config;

  final http.Client _httpClient;
  final bool _ownsClient;

  /// Sends a single [ApiErrorEvent] to `POST /api/v1/events/errors`.
  ///
  /// Never throws exceptions; returns an [ApiAlertReportResult] describing the
  /// exact delivery status.
  Future<ApiAlertReportResult> sendEvent(ApiErrorEvent event) async {
    try {
      final payloadMap = event.toJson();
      final jsonBody = jsonEncode(payloadMap);
      final bodyBytes = utf8.encode(jsonBody);

      // Guard against oversized payloads (max 16,384 bytes)
      if (bodyBytes.length > PayloadSanitizer.maxPayloadBytes) {
        return ApiAlertReportResult(
          status: ApiAlertDeliveryStatus.validationFailed,
          eventId: event.eventId,
          message:
              'Serialized payload size (${bodyBytes.length} bytes) exceeds maximum allowed ${PayloadSanitizer.maxPayloadBytes} bytes.',
        );
      }

      final response = await _httpClient
          .post(
            config.ingestionUri,
            headers: <String, String>{
              'Content-Type': 'application/json; charset=utf-8',
              'Accept': 'application/json',
              'X-App-Integration-Key': config.integrationKey,
              'User-Agent':
                  'apiissues/1.0.0 (${config.platform.wireValue})',
            },
            body: jsonBody,
          )
          .timeout(config.timeout);

      return _parseServerResponse(event.eventId, response);
    } catch (error) {
      config.onDebugLog?.call(
        'Transport error while sending event ${event.eventId} to ${config.ingestionUri}',
        error: error,
      );
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.transportFailed,
        eventId: event.eventId,
        message: PayloadSanitizer.sanitizeErrorMessage(error.toString()),
      );
    }
  }

  ApiAlertReportResult _parseServerResponse(
    String eventId,
    http.Response response,
  ) {
    final statusCode = response.statusCode;
    Map<String, Object?>? decoded;

    if (response.body.trim().isNotEmpty) {
      try {
        final raw = jsonDecode(response.body);
        if (raw is Map<String, Object?>) {
          decoded = raw;
        } else if (raw is Map) {
          decoded = raw.map(
            (Object? key, Object? value) => MapEntry(key.toString(), value),
          );
        }
      } catch (_) {
        // Non-JSON response body (e.g. reverse proxy 502/503 HTML page)
      }
    }

    final serverStatus = decoded?['status']?.toString();
    final serverErrorCode = decoded?['error_code']?.toString();
    final serverMessage = decoded?['message']?.toString();
    final receivedAt = decoded?['received_at']?.toString();

    // Parse Retry-After from either JSON body (`retry_after_seconds`) or HTTP header (`Retry-After`)
    final retryAfterBodyRaw = decoded?['retry_after_seconds'];
    final bodyRetryAfter = retryAfterBodyRaw is int
        ? retryAfterBodyRaw
        : int.tryParse('$retryAfterBodyRaw');
    final headerRetryAfter = RetryScheduler.parseRetryAfterHeader(
      response.headers['retry-after'] ?? response.headers['Retry-After'],
    );
    final retryAfterSeconds = bodyRetryAfter ?? headerRetryAfter;

    // 201 Created -> Synchronous MySQL persistence
    if (statusCode == 201 || serverStatus == 'accepted') {
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.accepted,
        eventId: eventId,
        httpStatusCode: statusCode,
        message: serverMessage ?? 'Error event recorded.',
        receivedAt: receivedAt,
      );
    }

    // 202 Accepted -> Queued in durable backend Queue
    if (statusCode == 202 || serverStatus == 'queued') {
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.queued,
        eventId: eventId,
        httpStatusCode: statusCode,
        message:
            serverMessage ?? 'Error event accepted for asynchronous processing.',
        receivedAt: receivedAt,
      );
    }

    // 200 OK -> Duplicate event_id idempotently ignored
    if (statusCode == 200 || serverStatus == 'duplicate_ignored') {
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.duplicateIgnored,
        eventId: eventId,
        httpStatusCode: statusCode,
        message:
            serverMessage ?? 'Duplicate event_id detected; existing record preserved.',
        receivedAt: receivedAt,
      );
    }

    // 401 Unauthorized -> Invalid or revoked X-App-Integration-Key (non-retryable)
    if (statusCode == 401) {
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.unauthorized,
        eventId: eventId,
        httpStatusCode: statusCode,
        serverErrorCode: serverErrorCode ?? 'UNAUTHORIZED_INTEGRATION',
        message: serverMessage ??
            'Invalid, missing, or revoked integration credential.',
      );
    }

    // 403 Forbidden -> Application archived (non-retryable)
    if (statusCode == 403) {
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.archivedRejected,
        eventId: eventId,
        httpStatusCode: statusCode,
        serverErrorCode: serverErrorCode ?? 'APPLICATION_ARCHIVED',
        message: serverMessage ??
            'This application is archived and no longer accepts new error telemetry.',
      );
    }

    // 404 Not Found -> Unrecognized app_id (non-retryable)
    if (statusCode == 404) {
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.unknownApplication,
        eventId: eventId,
        httpStatusCode: statusCode,
        serverErrorCode: serverErrorCode ?? 'UNKNOWN_APPLICATION',
        message: serverMessage ?? 'Unrecognized app_id.',
      );
    }

    // 400 Bad Request, 413 Payload Too Large, or 422 Unprocessable Entity (non-retryable)
    if (statusCode == 400 || statusCode == 413 || statusCode == 422) {
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.validationFailed,
        eventId: eventId,
        httpStatusCode: statusCode,
        serverErrorCode: serverErrorCode ?? 'VALIDATION_ERROR',
        message:
            serverMessage ?? 'The submitted error event payload failed validation.',
      );
    }

    // 429 Too Many Requests (retryable after backoff / Retry-After)
    if (statusCode == 429) {
      return ApiAlertReportResult(
        status: ApiAlertDeliveryStatus.rateLimited,
        eventId: eventId,
        httpStatusCode: statusCode,
        serverErrorCode: serverErrorCode ?? 'RATE_LIMITED',
        message: serverMessage ??
            'Too many error reporting requests. Please back off and retry later.',
        retryAfterSeconds: retryAfterSeconds,
      );
    }

    // 5xx (including 503 with Retry-After) or other unexpected transient status code
    return ApiAlertReportResult(
      status: ApiAlertDeliveryStatus.transportFailed,
      eventId: eventId,
      httpStatusCode: statusCode,
      serverErrorCode: serverErrorCode ?? 'INTERNAL_INGESTION_ERROR',
      message: serverMessage ??
          'Unexpected server response (HTTP $statusCode) while reporting event.',
      retryAfterSeconds: statusCode == 503 ? retryAfterSeconds : null,
    );
  }

  /// Closes the underlying `http.Client` if created internally by this transport.
  void close() {
    if (_ownsClient) {
      _httpClient.close();
    }
  }
}

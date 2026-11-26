import 'package:meta/meta.dart';

/// Outcome categories when reporting an error event to the apiissues.com.
enum ApiAlertDeliveryStatus {
  /// Event was stored synchronously in MySQL (`201 Created`, `status: accepted`).
  accepted,

  /// Event was accepted into the durable backend queue (`202 Accepted`, `status: queued`).
  queued,

  /// Event was recognized as a duplicate `event_id` and safely ignored (`200 OK`, `status: duplicate_ignored`).
  duplicateIgnored,

  /// Event failed transient delivery (network outage, timeout, 429, or 5xx) and was placed in the retry buffer.
  bufferedForRetry,

  /// Reporting was skipped because the SDK is currently disabled (`enabled: false`).
  skippedDisabled,

  /// Reporting was skipped because the target URL is the apiissues.com ingestion endpoint itself.
  skippedSelfReport,

  /// Reporting was skipped because the endpoint matched an ignored pattern.
  skippedIgnoredEndpoint,

  /// Reporting was skipped because the HTTP status code is not configured for reporting.
  skippedStatusCode,

  /// Rejected by the server with `401 Unauthorized` (invalid/revoked `X-App-Integration-Key`).
  unauthorized,

  /// Rejected by the server with `403 Forbidden` (`APPLICATION_ARCHIVED`).
  archivedRejected,

  /// Rejected by the server with `404 Not Found` (`UNKNOWN_APPLICATION`).
  unknownApplication,

  /// Rejected by the server with `422 Unprocessable Entity` (`VALIDATION_ERROR`).
  validationFailed,

  /// Rejected by the server with `429 Too Many Requests` (`RATE_LIMITED`).
  rateLimited,

  /// Transport or unexpected error occurred and retry buffer was disabled or full.
  transportFailed,
}

/// Detailed result returned by `ApiAlert` reporting calls.
///
/// The SDK never throws exceptions into the host mobile application; instead,
/// callers that await reporting receive an [ApiAlertReportResult].
@immutable
class ApiAlertReportResult {
  const ApiAlertReportResult({
    required this.status,
    this.eventId,
    this.httpStatusCode,
    this.serverErrorCode,
    this.message,
    this.receivedAt,
    this.retryAfterSeconds,
  });

  /// Delivery status outcome.
  final ApiAlertDeliveryStatus status;

  /// Generated or supplied `event_id` of the telemetry event.
  final String? eventId;

  /// HTTP status code returned by the apiissues.com backend, if reached.
  final int? httpStatusCode;

  /// Machine-readable error code returned by the backend (e.g. `APPLICATION_ARCHIVED`).
  final String? serverErrorCode;

  /// Human-readable message describing the outcome.
  final String? message;

  /// ISO-8601 server receipt timestamp (`received_at`) when accepted/queued.
  final String? receivedAt;

  /// Recommended backoff window when `status == ApiAlertDeliveryStatus.rateLimited`.
  final int? retryAfterSeconds;

  /// Returns `true` if the backend durably accepted, queued, or deduplicated the event.
  bool get isDelivered =>
      status == ApiAlertDeliveryStatus.accepted ||
      status == ApiAlertDeliveryStatus.queued ||
      status == ApiAlertDeliveryStatus.duplicateIgnored;

  /// Returns `true` if the failure is transient and eligible for retry.
  bool get isRetryable =>
      status == ApiAlertDeliveryStatus.bufferedForRetry ||
      status == ApiAlertDeliveryStatus.rateLimited ||
      status == ApiAlertDeliveryStatus.transportFailed;

  @override
  String toString() {
    return 'ApiAlertReportResult(status: ${status.name}, eventId: $eventId, '
        'httpStatusCode: $httpStatusCode, serverErrorCode: $serverErrorCode, '
        'message: $message)';
  }
}

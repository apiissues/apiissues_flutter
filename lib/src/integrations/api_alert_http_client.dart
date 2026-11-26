import 'dart:async';

import 'package:http/http.dart' as http;

import '../client/api_alert_client.dart';
import '../models/api_error_type.dart';
import '../security/payload_sanitizer.dart';

/// Drop-in `http.BaseClient` wrapper for Flutter applications using `package:http`.
///
/// Automatically measures request duration and reports configured HTTP failure
/// status codes (defaulting to HTTP `5xx` and `429`) as well as socket, DNS,
/// TLS, and timeout exceptions to the centralized apiissues.com without
/// altering the response stream or exception behavior observed by the host app.
///
/// By default, raw server response bodies are NEVER transmitted in `error_message`
/// unless `ApiAlertConfig.includeSanitizedResponseBody` or [captureResponseSnippet]
/// is explicitly enabled.
class ApiAlertHttpClient extends http.BaseClient {
  ApiAlertHttpClient({
    http.Client? innerClient,
    ApiAlert? alertClient,
    this.captureResponseSnippet = false,
  })  : _inner = innerClient ?? http.Client(),
        _ownsInner = innerClient == null,
        _explicitAlertClient = alertClient;

  final http.Client _inner;
  final bool _ownsInner;
  final ApiAlert? _explicitAlertClient;

  /// When `true` (or when `alert.config.includeSanitizedResponseBody` is `true`),
  /// the client reads the response bytes on reported errors to extract a sanitized
  /// error snippet and re-wraps the stream so downstream callers still read the
  /// full body untouched.
  ///
  /// Defaults to `false` so only generic HTTP status messages (`HTTP 500 Internal Server Error`)
  /// are reported by default.
  final bool captureResponseSnippet;

  ApiAlert? get _alert => _explicitAlertClient ?? ApiAlert.maybeInstance;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final alert = _alert;
    final requestUrl = request.url.toString();

    // Never intercept requests when disabled or targeting the apiissues.com ingestion endpoint itself
    if (alert == null ||
        !alert.isEnabled ||
        request.headers.containsKey('X-Api-Alert-Ignore') ||
        PayloadSanitizer.isSelfReportingEndpoint(
          requestUrl,
          reportingBaseUrl: alert.config.baseUrl,
        )) {
      return _inner.send(request);
    }

    final stopwatch = Stopwatch()..start();

    try {
      final streamedResponse = await _inner.send(request);
      stopwatch.stop();

      // Skip if backend explicitly flagged the response to be ignored
      if (streamedResponse.headers['x-api-alert-ignore'] == 'true' ||
          streamedResponse.headers['X-Api-Alert-Ignore'] == 'true') {
        return streamedResponse;
      }

      final statusCode = streamedResponse.statusCode;
      if (!alert.config.shouldReportStatusCode(statusCode)) {
        return streamedResponse;
      }

      final shouldReadBody =
          captureResponseSnippet || alert.config.includeSanitizedResponseBody;

      if (!shouldReadBody) {
        final genericMessage = PayloadSanitizer.genericHttpStatusMessage(
          statusCode,
          reasonPhrase: streamedResponse.reasonPhrase,
        );

        unawaited(
          alert.reportFailure(
            endpoint: requestUrl,
            method: request.method,
            statusCode: statusCode,
            errorType: ApiErrorType.fromStatusCode(statusCode).code,
            errorMessage: genericMessage,
            durationMs: stopwatch.elapsedMilliseconds,
          ),
        );
        return streamedResponse;
      }

      // Safely read bytes once, extract a sanitized diagnostic message, and reconstruct the stream
      final bodyBytes = await streamedResponse.stream.toBytes();
      final extractedMessage = _extractErrorMessageFromBytes(
        bodyBytes,
        statusCode: statusCode,
        reasonPhrase: streamedResponse.reasonPhrase,
      );

      unawaited(
        alert.reportFailure(
          endpoint: requestUrl,
          method: request.method,
          statusCode: statusCode,
          errorType: ApiErrorType.fromStatusCode(statusCode).code,
          errorMessage: extractedMessage,
          durationMs: stopwatch.elapsedMilliseconds,
        ),
      );

      return http.StreamedResponse(
        http.ByteStream.fromBytes(bodyBytes),
        streamedResponse.statusCode,
        contentLength: streamedResponse.contentLength,
        request: streamedResponse.request,
        headers: streamedResponse.headers,
        isRedirect: streamedResponse.isRedirect,
        persistentConnection: streamedResponse.persistentConnection,
        reasonPhrase: streamedResponse.reasonPhrase,
      );
    } catch (error) {
      stopwatch.stop();

      unawaited(
        alert.reportException(
          endpoint: requestUrl,
          method: request.method,
          error: error,
          durationMs: stopwatch.elapsedMilliseconds,
        ),
      );

      rethrow;
    }
  }

  String _extractErrorMessageFromBytes(
    List<int> bytes, {
    required int statusCode,
    required String? reasonPhrase,
  }) {
    final defaultMsg = PayloadSanitizer.genericHttpStatusMessage(
      statusCode,
      reasonPhrase: reasonPhrase,
    );

    if (bytes.isEmpty) {
      return defaultMsg;
    }

    try {
      final slice = bytes.length > 512 ? bytes.sublist(0, 512) : bytes;
      final text = PayloadSanitizer.sanitizeErrorMessage(
        String.fromCharCodes(slice).trim(),
      );
      if (text.isEmpty) {
        return defaultMsg;
      }
      return '$defaultMsg - $text';
    } catch (_) {
      return defaultMsg;
    }
  }

  @override
  void close() {
    if (_ownsInner) {
      _inner.close();
    }
    super.close();
  }
}

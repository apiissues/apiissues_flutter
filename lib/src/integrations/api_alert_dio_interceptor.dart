import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../client/api_alert_client.dart';
import '../models/api_error_type.dart';
import '../security/payload_sanitizer.dart';

/// Drop-in `package:dio` [Interceptor] for automatically reporting API failures
/// across Flutter mobile applications to the centralized apiissues.com.
///
/// Key guarantees:
/// - Applies the exact same `alert.config.shouldReportStatusCode(statusCode)`
///   rules in BOTH `onResponse` (custom `validateStatus`) and `onError` (`DioException`).
/// - Defaults to reporting HTTP `5xx` and `429` while ignoring standard HTTP `4xx`
///   responses unless configured in `ApiAlertConfig`.
/// - Prevents duplicate reporting across `onResponse` and `onError`.
/// - Excludes cancelled requests (`DioExceptionType.cancel`) by default.
/// - Handles network/timeout exceptions with `null` HTTP status codes.
/// - Never transmits raw response bodies unless `includeSanitizedResponseBody: true`
///   is explicitly enabled in `ApiAlertConfig`.
class ApiAlertDioInterceptor extends Interceptor {
  ApiAlertDioInterceptor({
    ApiAlert? alertClient,
  }) : _explicitAlertClient = alertClient;

  static const String _startTimeExtraKey = '_api_alert_start_epoch_ms';
  static const String _alreadyReportedExtraKey = '_api_alert_reported';

  final ApiAlert? _explicitAlertClient;

  ApiAlert? get _alert => _explicitAlertClient ?? ApiAlert.maybeInstance;

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    options.extra[_startTimeExtraKey] = DateTime.now().millisecondsSinceEpoch;
    handler.next(options);
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    final alert = _alert;
    final statusCode = response.statusCode;

    // Handle cases where Dio's validateStatus is configured to allow 4xx/5xx responses
    if (alert != null &&
        alert.isEnabled &&
        statusCode != null &&
        response.requestOptions.extra[_alreadyReportedExtraKey] != true &&
        alert.config.shouldReportStatusCode(statusCode)) {
      final requestUri = response.requestOptions.uri.toString();
      final ignoreHeader =
          response.headers.value('X-Api-Alert-Ignore') ??
          response.headers.value('x-api-alert-ignore');

      if (ignoreHeader != 'true' &&
          !PayloadSanitizer.isSelfReportingEndpoint(
            requestUri,
            reportingBaseUrl: alert.config.baseUrl,
          )) {
        response.requestOptions.extra[_alreadyReportedExtraKey] = true;
        final durationMs = _computeDurationMs(response.requestOptions);
        final message = _buildHttpResponseMessage(
          response,
          statusCode: statusCode,
          includeSanitizedBody: alert.config.includeSanitizedResponseBody,
        );

        unawaited(
          alert.reportFailure(
            endpoint: requestUri,
            method: response.requestOptions.method,
            statusCode: statusCode,
            errorType: ApiErrorType.fromStatusCode(statusCode).code,
            errorMessage: message,
            durationMs: durationMs,
          ),
        );
      }
    }

    handler.next(response);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final alert = _alert;

    if (alert != null &&
        alert.isEnabled &&
        err.requestOptions.extra[_alreadyReportedExtraKey] != true) {
      final requestUri = err.requestOptions.uri.toString();
      final ignoreHeader =
          err.response?.headers.value('X-Api-Alert-Ignore') ??
          err.response?.headers.value('x-api-alert-ignore');

      if (ignoreHeader != 'true' &&
          !PayloadSanitizer.isSelfReportingEndpoint(
            requestUri,
            reportingBaseUrl: alert.config.baseUrl,
          )) {
        // 1. Exclude cancelled requests unless explicitly opted in
        if (err.type == DioExceptionType.cancel &&
            !alert.config.reportCancelledRequests) {
          handler.next(err);
          return;
        }

        final statusCode = err.response?.statusCode;

        // 2. Apply the exact same shouldReportStatusCode() rules when an HTTP status code is present
        if (statusCode != null) {
          if (!alert.config.shouldReportStatusCode(statusCode)) {
            handler.next(err);
            return;
          }
        } else {
          // 3. When statusCode is null (network, DNS, TLS, or timeout exception), check network policy
          if (err.type != DioExceptionType.cancel &&
              !alert.config.reportNetworkAndTimeoutErrors) {
            handler.next(err);
            return;
          }
        }

        err.requestOptions.extra[_alreadyReportedExtraKey] = true;
        final durationMs = _computeDurationMs(err.requestOptions);
        final errorType = _classifyDioException(err, statusCode);
        final errorMessage = _buildDioErrorMessage(
          err,
          statusCode: statusCode,
          includeSanitizedBody: alert.config.includeSanitizedResponseBody,
        );

        unawaited(
          alert.reportFailure(
            endpoint: requestUri,
            method: err.requestOptions.method,
            statusCode: statusCode,
            errorType: errorType.code,
            errorMessage: errorMessage,
            durationMs: durationMs,
          ),
        );
      }
    }

    handler.next(err);
  }

  int? _computeDurationMs(RequestOptions options) {
    final startMs = options.extra[_startTimeExtraKey];
    if (startMs is int) {
      final elapsed = DateTime.now().millisecondsSinceEpoch - startMs;
      return elapsed < 0 ? 0 : elapsed;
    }
    return null;
  }

  ApiErrorType _classifyDioException(DioException err, int? statusCode) {
    switch (err.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.transformTimeout:
        return ApiErrorType.timeout;
      case DioExceptionType.badCertificate:
        return ApiErrorType.sslError;
      case DioExceptionType.cancel:
        return ApiErrorType.cancelled;
      case DioExceptionType.connectionError:
        return ApiErrorType.networkError;
      case DioExceptionType.badResponse:
        return ApiErrorType.fromStatusCode(statusCode);
      case DioExceptionType.unknown:
        if (statusCode != null) {
          return ApiErrorType.fromStatusCode(statusCode);
        }
        if (err.error != null) {
          return ApiErrorType.fromException(err.error!);
        }
        return ApiErrorType.networkError;
    }
  }

  String _buildDioErrorMessage(
    DioException err, {
    required int? statusCode,
    required bool includeSanitizedBody,
  }) {
    final response = err.response;
    if (response != null && statusCode != null) {
      return _buildHttpResponseMessage(
        response,
        statusCode: statusCode,
        includeSanitizedBody: includeSanitizedBody,
      );
    }

    if (err.message != null && err.message!.trim().isNotEmpty) {
      return PayloadSanitizer.sanitizeErrorMessage(err.message!.trim());
    }

    if (err.error != null) {
      return PayloadSanitizer.sanitizeErrorMessage(err.error.toString());
    }

    return 'DioException (${err.type.name}) on ${err.requestOptions.method} ${PayloadSanitizer.sanitizeEndpoint(err.requestOptions.uri.toString())}';
  }

  String _buildHttpResponseMessage(
    Response<dynamic> response, {
    required int statusCode,
    required bool includeSanitizedBody,
  }) {
    final genericPrefix = PayloadSanitizer.genericHttpStatusMessage(
      statusCode,
      reasonPhrase: response.statusMessage,
    );

    if (!includeSanitizedBody) {
      return genericPrefix;
    }

    final data = response.data;
    if (data == null) {
      return genericPrefix;
    }

    if (data is Map) {
      final dynamic messageField =
          data['message'] ?? data['error_message'] ?? data['error'] ?? data['detail'];
      if (messageField != null && messageField.toString().trim().isNotEmpty) {
        return PayloadSanitizer.sanitizeErrorMessage(
          '$genericPrefix: ${messageField.toString().trim()}',
        );
      }
      try {
        return PayloadSanitizer.sanitizeErrorMessage(
          '$genericPrefix: ${jsonEncode(data)}',
        );
      } catch (_) {
        return genericPrefix;
      }
    }

    if (data is String && data.trim().isNotEmpty) {
      return PayloadSanitizer.sanitizeErrorMessage(
        '$genericPrefix: ${data.trim()}',
      );
    }

    return genericPrefix;
  }
}

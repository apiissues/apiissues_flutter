/// Standardized API failure categories aligned with the apiissues.com
/// backend backend and administrative dashboard.
///
/// All wire values conform to `/^[A-Za-z0-9_.-]+$/` and max length 64.
enum ApiErrorType {
  /// Request timed out during connection, send, or response read (`TIMEOUT`).
  timeout('TIMEOUT'),

  /// Socket, DNS, offline, or low-level network connectivity failure (`NETWORK_ERROR`).
  networkError('NETWORK_ERROR'),

  /// TLS/SSL handshake or certificate verification error (`SSL_ERROR`).
  sslError('SSL_ERROR'),

  /// HTTP 401 Unauthorized (`UNAUTHORIZED`).
  unauthorized('UNAUTHORIZED'),

  /// HTTP 403 Forbidden (`FORBIDDEN`).
  forbidden('FORBIDDEN'),

  /// HTTP 404 Not Found (`NOT_FOUND`).
  notFound('NOT_FOUND'),

  /// HTTP 408 Request Timeout (`TIMEOUT`).
  requestTimeout('TIMEOUT'),

  /// HTTP 422 Unprocessable Entity (`VALIDATION_ERROR`).
  validationError('VALIDATION_ERROR'),

  /// HTTP 429 Too Many Requests (`RATE_LIMITED`).
  rateLimited('RATE_LIMITED'),

  /// General HTTP 4xx Client Error (`CLIENT_ERROR`).
  clientError('CLIENT_ERROR'),

  /// HTTP 500 Internal Server Error (`SERVER_ERROR`).
  serverError('SERVER_ERROR'),

  /// HTTP 502 Bad Gateway (`BAD_GATEWAY`).
  badGateway('BAD_GATEWAY'),

  /// HTTP 503 Service Unavailable (`SERVICE_UNAVAILABLE`).
  serviceUnavailable('SERVICE_UNAVAILABLE'),

  /// HTTP 504 Gateway Timeout (`GATEWAY_TIMEOUT`).
  gatewayTimeout('GATEWAY_TIMEOUT'),

  /// Request was cancelled by the caller (`REQUEST_CANCELLED`).
  cancelled('REQUEST_CANCELLED'),

  /// Malformed response payload or unexpected serialization error (`PARSE_ERROR`).
  parseError('PARSE_ERROR'),

  /// Fallback category when a more specific error type cannot be determined (`UNKNOWN_ERROR`).
  unknownError('UNKNOWN_ERROR');

  const ApiErrorType(this.code);

  /// Uppercase snake_case code transmitted to `/api/v1/events/errors`.
  final String code;

  /// Classifies an HTTP status code (`100..599`) into a standardized [ApiErrorType].
  static ApiErrorType fromStatusCode(int? statusCode) {
    if (statusCode == null) {
      return ApiErrorType.networkError;
    }

    switch (statusCode) {
      case 401:
        return ApiErrorType.unauthorized;
      case 403:
        return ApiErrorType.forbidden;
      case 404:
        return ApiErrorType.notFound;
      case 408:
        return ApiErrorType.timeout;
      case 422:
        return ApiErrorType.validationError;
      case 429:
        return ApiErrorType.rateLimited;
      case 502:
        return ApiErrorType.badGateway;
      case 503:
        return ApiErrorType.serviceUnavailable;
      case 504:
        return ApiErrorType.gatewayTimeout;
      default:
        if (statusCode >= 500 && statusCode <= 599) {
          return ApiErrorType.serverError;
        }
        if (statusCode >= 400 && statusCode <= 499) {
          return ApiErrorType.clientError;
        }
        return ApiErrorType.unknownError;
    }
  }

  /// Classifies an arbitrary Dart/Flutter exception into an [ApiErrorType].
  static ApiErrorType fromException(Object error) {
    final runtimeType = error.runtimeType.toString().toLowerCase();
    final message = error.toString().toLowerCase();

    if (runtimeType.contains('timeout') ||
        message.contains('timed out') ||
        message.contains('timeoutexception')) {
      return ApiErrorType.timeout;
    }

    if (runtimeType.contains('handshake') ||
        runtimeType.contains('certificate') ||
        runtimeType.contains('tls') ||
        message.contains('handshakeexception') ||
        message.contains('certificate_verify_failed')) {
      return ApiErrorType.sslError;
    }

    if (runtimeType.contains('format') ||
        message.contains('formatexception')) {
      return ApiErrorType.parseError;
    }

    if (runtimeType.contains('socket') ||
        runtimeType.contains('clientexception') ||
        runtimeType.contains('network') ||
        message.contains('socketexception') ||
        message.contains('failed host lookup') ||
        message.contains('connection refused') ||
        message.contains('connection reset') ||
        message.contains('network is unreachable')) {
      return ApiErrorType.networkError;
    }

    return ApiErrorType.unknownError;
  }
}

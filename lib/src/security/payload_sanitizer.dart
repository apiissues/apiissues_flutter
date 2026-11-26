/// Developer-defined rule that maps matching endpoint paths to a canonical
/// route template (e.g. `RegExp(r'^/api/v1/users/[^/]+/cards/[^/]+$')` ->
/// `'/api/v1/users/:userId/cards/:cardId'`).
class EndpointTemplateRule {
  const EndpointTemplateRule({
    required this.pattern,
    required this.replacement,
  });

  /// Regular expression matched against the query-stripped endpoint path.
  final RegExp pattern;

  /// Canonical template replacement string (supports `$1`, `$2` group references
  /// when used with `replaceAllMapped`, or a static template path).
  final String replacement;
}

/// Security and privacy sanitizer that enforces all apiissues.com backend
/// rules and strips PII/credentials before a telemetry payload is queued or transmitted.
class PayloadSanitizer {
  PayloadSanitizer._();

  /// Maximum allowed JSON payload size in bytes (`config('api_alert.max_payload_bytes')`).
  static const int maxPayloadBytes = 16384;

  /// Maximum allowed endpoint length in characters.
  static const int maxEndpointLength = 255;

  /// Maximum allowed error message length in characters.
  static const int maxErrorMessageLength = 2000;

  /// Maximum allowed application version length in characters.
  static const int maxAppVersionLength = 48;

  /// Maximum allowed BCP-47 language tag length in characters.
  static const int maxLanguageLength = 35;

  /// Maximum allowed request duration in milliseconds (10 minutes).
  static const int maxDurationMs = 600000;

  /// Default language when none is provided (`en`).
  static const String defaultLanguage = 'en';

  static final RegExp _languageTagRegex = RegExp(
    r'^[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*$',
  );

  /// Permitted HTTP methods in `ReportApiErrorEventRequest`.
  static const Set<String> allowedHttpMethods = <String>{
    'GET',
    'POST',
    'PUT',
    'PATCH',
    'DELETE',
    'HEAD',
    'OPTIONS',
  };

  /// Paths blocked from recursive self-reporting (`config('api_alert.self_reporting_blocked_paths')`).
  static const List<String> blockedSelfReportPaths = <String>[
    '/api/v1/events/errors',
    'api/v1/events/errors',
    '/events/errors',
    '/api/v1/error-events',
    'api/v1/error-events',
    '/error-events',
  ];

  /// Sensitive top-level payload keys rejected by the backend (`config('api_alert.forbidden_payload_keys')`).
  static const Set<String> forbiddenPayloadKeys = <String>{
    'password',
    'passcode',
    'secret',
    'client_secret',
    'access_token',
    'refresh_token',
    'id_token',
    'authorization',
    'cookie',
    'set_cookie',
    'credit_card',
    'ssn',
  };

  static final RegExp _bearerRegex = RegExp(
    r'Bearer\s+[A-Za-z0-9\-._~+/]+=*',
    caseSensitive: false,
  );

  static final RegExp _basicAuthRegex = RegExp(
    r'Basic\s+[A-Za-z0-9+/=]+',
    caseSensitive: false,
  );

  static final RegExp _jwtRegex = RegExp(
    r'eyJ[A-Za-z0-9_-]+\.eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+',
  );

  static final RegExp _emailRegex = RegExp(
    r'[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}',
  );

  static final RegExp _uuidRegex = RegExp(
    r'\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b',
  );

  static final RegExp _querySecretRegex = RegExp(
    r'([?&](?:api_key|apikey|token|access_token|refresh_token|id_token|secret|client_secret|password|passcode|key|signature|session|cookie|auth)=)[^&\s]+',
    caseSensitive: false,
  );

  static final RegExp _keyValueSecretRegex = RegExp(
    r'''(["']?(?:password|passcode|secret|client_secret|access_token|refresh_token|id_token|authorization|cookie|set-cookie|set_cookie|api_key|apikey|credit_card|ssn)["']?\s*[:=]\s*["']?)([^"',\s\r\n}]+)''',
    caseSensitive: false,
  );

  static final RegExp _urlCredentialsRegex = RegExp(
    r'(https?://)([^/\s:@]+:[^/\s@]+@)',
    caseSensitive: false,
  );

  static final RegExp _validErrorTypeRegex = RegExp(r'^[A-Za-z0-9_.-]+$');

  static final RegExp _segmentUuidRegex = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );

  static final RegExp _segmentNumericIdRegex = RegExp(r'^\d+$');

  static final RegExp _segmentHexIdRegex = RegExp(r'^[0-9a-fA-F]{12,}$');

  static final RegExp _segmentLongTokenRegex = RegExp(
    r'^[A-Za-z0-9_-]{24,}$',
  );

  /// Extracts a clean path from [rawUrlOrPath], strips query parameters,
  /// userinfo credentials, and fragments, applies optional [endpointTemplates]
  /// and dynamic segment normalization (`:uuid`, `:id`, `:email`, `:token`),
  /// ensures a leading `/`, and truncates to [maxEndpointLength].
  static String sanitizeEndpoint(
    String rawUrlOrPath, {
    List<EndpointTemplateRule> endpointTemplates = const <EndpointTemplateRule>[],
    bool normalizeDynamicSegments = true,
  }) {
    final trimmed = rawUrlOrPath.trim();
    if (trimmed.isEmpty) {
      return '/unknown';
    }

    String pathOnly;
    final withoutQueryOrHash = trimmed.split('?').first.split('#').first.trim();
    final parsedUri = Uri.tryParse(withoutQueryOrHash);
    if (parsedUri != null &&
        (parsedUri.hasScheme || parsedUri.host.isNotEmpty)) {
      pathOnly = parsedUri.path.isEmpty ? '/' : parsedUri.path;
    } else {
      pathOnly = withoutQueryOrHash;
    }

    if (pathOnly.isEmpty) {
      pathOnly = '/';
    } else if (!pathOnly.startsWith('/')) {
      pathOnly = '/$pathOnly';
    }

    // Collapse accidental double slashes in paths while keeping single leading slash
    pathOnly = pathOnly.replaceAll(RegExp(r'/+'), '/');

    // 1. Apply developer-configured endpoint template rules first
    for (final rule in endpointTemplates) {
      if (rule.pattern.hasMatch(pathOnly)) {
        pathOnly = pathOnly.replaceAll(rule.pattern, rule.replacement);
        break;
      }
    }

    // 2. Replace sensitive dynamic path segments (UUIDs, emails, JWTs, numeric IDs, long tokens)
    if (normalizeDynamicSegments && pathOnly != '/') {
      final rawSegments = pathOnly.split('/');
      final normalizedSegments = <String>[];

      for (var i = 0; i < rawSegments.length; i++) {
        final segment = rawSegments[i];
        if (segment.isEmpty) {
          normalizedSegments.add('');
          continue;
        }
        normalizedSegments.add(_sanitizeSinglePathSegment(segment));
      }

      pathOnly = normalizedSegments.join('/');
      if (!pathOnly.startsWith('/')) {
        pathOnly = '/$pathOnly';
      }
    }

    if (pathOnly.length > maxEndpointLength) {
      return pathOnly.substring(0, maxEndpointLength);
    }
    return pathOnly;
  }

  static String _sanitizeSinglePathSegment(String segment) {
    // Keep standard API version prefixes intact (v1, v2, v3...)
    if (RegExp(r'^v\d+(\.\d+)?$', caseSensitive: false).hasMatch(segment)) {
      return segment;
    }

    // Keep already-templated placeholders (:id, :uuid, {id})
    if (segment.startsWith(':') ||
        (segment.startsWith('{') && segment.endsWith('}'))) {
      return segment;
    }

    // Replace JWTs embedded in paths
    if (_jwtRegex.hasMatch(segment)) {
      return ':token';
    }

    // Replace email addresses embedded in paths
    if (_emailRegex.hasMatch(segment)) {
      return ':email';
    }

    // Replace standard UUIDs
    if (_segmentUuidRegex.hasMatch(segment)) {
      return ':uuid';
    }

    // Replace pure numeric resource IDs (e.g. /users/94821 -> /users/:id)
    if (_segmentNumericIdRegex.hasMatch(segment)) {
      return ':id';
    }

    // Replace 12+ character hex strings (e.g. MongoDB ObjectIds, hashes)
    if (_segmentHexIdRegex.hasMatch(segment)) {
      return ':id';
    }

    // Replace prefixed user/session/token identifiers (e.g. usr_12345, tok_abcdef, sess_999)
    if (RegExp(
      r'^(?:usr|user|cus|cust|tok|token|sess|key|acct|order|inv|tx|txn)_[A-Za-z0-9]{4,}$',
      caseSensitive: false,
    ).hasMatch(segment)) {
      return ':id';
    }

    // Replace opaque high-entropy tokens >= 24 chars containing digits
    if (_segmentLongTokenRegex.hasMatch(segment) &&
        RegExp(r'\d').hasMatch(segment)) {
      return ':token';
    }

    return segment;
  }

  /// Checks whether [rawUrlOrEndpoint] points to the apiissues.com ingestion
  /// endpoint (`/api/v1/events/errors`) or matches the configured [reportingBaseUrl]
  /// ingestion route, preventing recursive self-reporting loops.
  static bool isSelfReportingEndpoint(
    String rawUrlOrEndpoint, {
    String? reportingBaseUrl,
  }) {
    final trimmed = rawUrlOrEndpoint.trim().toLowerCase();
    if (trimmed.isEmpty) {
      return false;
    }

    final normalizedPath = sanitizeEndpoint(
      trimmed,
      normalizeDynamicSegments: false,
    ).toLowerCase();

    for (final blocked in blockedSelfReportPaths) {
      final blockedLower = blocked.toLowerCase();
      if (normalizedPath == blockedLower ||
          normalizedPath.endsWith('/api/v1/events/errors') ||
          normalizedPath.endsWith('/events/errors') ||
          normalizedPath.endsWith('/api/v1/error-events') ||
          normalizedPath.endsWith('/error-events')) {
        return true;
      }
    }

    if (reportingBaseUrl != null && reportingBaseUrl.trim().isNotEmpty) {
      final baseNormalized =
          reportingBaseUrl.trim().toLowerCase().replaceAll(RegExp(r'/+$'), '');
      if (trimmed.startsWith('$baseNormalized/api/v1/events/errors') ||
          trimmed.startsWith('$baseNormalized/events/errors') ||
          trimmed.startsWith('$baseNormalized/api/v1/error-events') ||
          trimmed.startsWith('$baseNormalized/error-events')) {
        return true;
      }
    }

    return false;
  }

  /// Normalizes an HTTP method to one of the backend-accepted uppercase verbs.
  static String normalizeHttpMethod(String rawMethod) {
    final upper = rawMethod.trim().toUpperCase();
    if (allowedHttpMethods.contains(upper)) {
      return upper;
    }
    return 'GET';
  }

  /// Sanitizes an error type string to satisfy `/^[A-Za-z0-9_.-]+$/` and max length 64.
  static String sanitizeErrorType(String rawErrorType) {
    final trimmed = rawErrorType.trim().toUpperCase();
    if (trimmed.isEmpty) {
      return 'UNKNOWN_ERROR';
    }

    final cleaned = trimmed.replaceAll(RegExp(r'[^A-Z0-9_.-]'), '_');
    if (cleaned.isEmpty || !_validErrorTypeRegex.hasMatch(cleaned)) {
      return 'UNKNOWN_ERROR';
    }

    if (cleaned.length > 64) {
      return cleaned.substring(0, 64);
    }
    return cleaned;
  }

  /// Returns a safe, generic HTTP status description that never includes raw
  /// server-generated response bodies or PII.
  static String genericHttpStatusMessage(
    int statusCode, {
    String? reasonPhrase,
  }) {
    final standardLabel = _standardReasonPhrase(statusCode) ??
        ((reasonPhrase != null && reasonPhrase.trim().isNotEmpty)
            ? reasonPhrase.trim()
            : 'HTTP Error');
    return 'HTTP $statusCode $standardLabel';
  }

  static String? _standardReasonPhrase(int statusCode) {
    switch (statusCode) {
      case 400:
        return 'Bad Request';
      case 401:
        return 'Unauthorized';
      case 403:
        return 'Forbidden';
      case 404:
        return 'Not Found';
      case 405:
        return 'Method Not Allowed';
      case 408:
        return 'Request Timeout';
      case 409:
        return 'Conflict';
      case 413:
        return 'Payload Too Large';
      case 422:
        return 'Unprocessable Entity';
      case 429:
        return 'Too Many Requests';
      case 500:
        return 'Internal Server Error';
      case 502:
        return 'Bad Gateway';
      case 503:
        return 'Service Unavailable';
      case 504:
        return 'Gateway Timeout';
      default:
        return null;
    }
  }

  /// Redacts Bearer tokens, Basic credentials, JWTs, query secrets, key-value
  /// secrets, URL userinfo, UUIDs, and email addresses from [rawMessage], and
  /// truncates to [maxErrorMessageLength] characters.
  static String sanitizeErrorMessage(
    String rawMessage, {
    String Function(String)? customScrubber,
  }) {
    var sanitized = rawMessage.trim();
    if (sanitized.isEmpty) {
      return 'Unknown API error occurred.';
    }

    sanitized = sanitized.replaceAll(_bearerRegex, 'Bearer [REDACTED]');
    sanitized = sanitized.replaceAll(_basicAuthRegex, 'Basic [REDACTED]');
    sanitized = sanitized.replaceAll(_jwtRegex, '[REDACTED_JWT]');
    sanitized = sanitized.replaceAll(_emailRegex, '[REDACTED_EMAIL]');
    sanitized = sanitized.replaceAll(_uuidRegex, '[REDACTED_UUID]');
    sanitized = sanitized.replaceAllMapped(
      _urlCredentialsRegex,
      (Match m) => '${m.group(1)}[REDACTED]@',
    );
    sanitized = sanitized.replaceAllMapped(
      _querySecretRegex,
      (Match m) => '${m.group(1)}[REDACTED]',
    );
    sanitized = sanitized.replaceAllMapped(
      _keyValueSecretRegex,
      (Match m) => '${m.group(1)}[REDACTED]',
    );

    // Strip any query string embedded inside a full URL in an exception string
    sanitized = sanitized.replaceAllMapped(
      RegExp(r'(https?://[^\s?#"<>]+)\?[^\s#"<>]+'),
      (Match m) => m.group(1)!,
    );

    if (customScrubber != null) {
      try {
        sanitized = customScrubber(sanitized).trim();
      } catch (_) {
        // Never allow a custom scrubber exception to break sanitization
      }
    }

    if (sanitized.isEmpty) {
      sanitized = 'Redacted API error.';
    }

    if (sanitized.length > maxErrorMessageLength) {
      return '${sanitized.substring(0, maxErrorMessageLength - 3)}...';
    }
    return sanitized;
  }

  /// Validates and normalizes `status_code` (`100..599` or `null`).
  static int? sanitizeStatusCode(int? statusCode) {
    if (statusCode == null) {
      return null;
    }
    if (statusCode < 100 || statusCode > 599) {
      return null;
    }
    return statusCode;
  }

  /// Clamps `duration_ms` to `0..600000` (`maxDurationMs`).
  static int? sanitizeDurationMs(int? durationMs) {
    if (durationMs == null) {
      return null;
    }
    if (durationMs < 0) {
      return 0;
    }
    if (durationMs > maxDurationMs) {
      return maxDurationMs;
    }
    return durationMs;
  }

  /// Sanitizes `app_version` to max 48 characters.
  static String? sanitizeAppVersion(String? appVersion) {
    if (appVersion == null) {
      return null;
    }
    final trimmed = appVersion.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    if (trimmed.length > maxAppVersionLength) {
      return trimmed.substring(0, maxAppVersionLength);
    }
    return trimmed;
  }

  /// Sanitizes a BCP-47 language tag (e.g. `en`, `en-US`, `ur-PK`).
  ///
  /// Accepts device locales with underscores (`en_US`) and normalizes them to
  /// hyphens (`en-US`). Falls back to [defaultLanguage] when invalid/empty.
  static String sanitizeLanguage(String? rawLanguage) {
    final trimmed = (rawLanguage?.trim() ?? '').replaceAll('_', '-');
    if (trimmed.isEmpty) {
      return defaultLanguage;
    }

    final candidate = trimmed.length > maxLanguageLength
        ? trimmed.substring(0, maxLanguageLength)
        : trimmed;

    if (!_languageTagRegex.hasMatch(candidate)) {
      return defaultLanguage;
    }

    // Preserve region casing conventions roughly: language lower, region upper.
    final parts = candidate.split('-');
    if (parts.isEmpty) {
      return defaultLanguage;
    }
    final buffer = StringBuffer(parts.first.toLowerCase());
    for (var i = 1; i < parts.length; i++) {
      final part = parts[i];
      buffer.write('-');
      if (part.length == 2 && RegExp(r'^[A-Za-z]{2}$').hasMatch(part)) {
        buffer.write(part.toUpperCase());
      } else {
        buffer.write(part);
      }
    }
    return buffer.toString();
  }

  /// Formats a UTC [DateTime] as second-precision ISO-8601 (`…Z`).
  static String formatUtcTimestamp(DateTime timestamp) {
    final utc = timestamp.toUtc();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}-'
        '${two(utc.month)}-${two(utc.day)}T'
        '${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)}Z';
  }
}

import 'package:meta/meta.dart';

import '../models/api_alert_platform.dart';
import '../security/payload_sanitizer.dart';
import '../storage/event_queue_store.dart';
import '../utils/detect_language.dart';
import '../utils/detect_platform.dart';

/// Callback signature for optional non-intrusive SDK diagnostic logging.
typedef ApiAlertDebugLogCallback = void Function(
  String message, {
  Object? error,
});

/// Configuration for the `apiissues` monitoring SDK.
///
/// Holds the backend base URL, permanent `app_id`, scoped `integrationKey`,
/// status-code filtering rules, privacy/endpoint template rules, persistent
/// offline queue settings, and exponential-backoff retry parameters.
@immutable
class ApiAlertConfig {
  /// Creates and validates an [ApiAlertConfig].
  ///
  /// By default:
  /// - Reports HTTP `5xx` (`500..599`) and HTTP `429` (`Too Many Requests`).
  /// - Does NOT automatically report other HTTP `4xx` responses unless
  ///   [reportClientErrors] is `true` or specific status codes are added to
  ///   [includedStatusCodes].
  /// - Strips query strings, replaces dynamic path segments (`:uuid`, `:id`),
  ///   and uses generic HTTP status messages rather than raw server response bodies.
  /// Production apiissues.com API host used when [baseUrl] is omitted.
  static const String defaultBaseUrl = 'https://apiissues.com';

  factory ApiAlertConfig({
    String baseUrl = defaultBaseUrl,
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
    List<EndpointTemplateRule> endpointTemplates = const <EndpointTemplateRule>[],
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
  }) {
    final normalizedBaseUrl = _normalizeAndValidateBaseUrl(
      baseUrl,
      allowInsecureHttp: allowInsecureHttp,
    );
    final normalizedAppId = _validateAppId(appId);
    final normalizedKey = _validateIntegrationKey(integrationKey);

    return ApiAlertConfig._internal(
      baseUrl: normalizedBaseUrl,
      appId: normalizedAppId,
      integrationKey: normalizedKey,
      platform: platform ?? detectPlatform(),
      language: PayloadSanitizer.sanitizeLanguage(
        (language != null && language.trim().isNotEmpty)
            ? language
            : detectDeviceLanguage(),
      ),
      appVersion: appVersion?.trim(),
      enabled: enabled,
      allowInsecureHttp: allowInsecureHttp,
      timeout: timeout,
      reportClientErrors: reportClientErrors,
      reportServerErrors: reportServerErrors,
      reportRateLimitErrors: reportRateLimitErrors,
      reportNetworkAndTimeoutErrors: reportNetworkAndTimeoutErrors,
      reportCancelledRequests: reportCancelledRequests,
      includedStatusCodes: Set<int>.unmodifiable(includedStatusCodes),
      ignoredStatusCodes: Set<int>.unmodifiable(ignoredStatusCodes),
      ignoredEndpointPatterns:
          List<RegExp>.unmodifiable(ignoredEndpointPatterns),
      endpointTemplates:
          List<EndpointTemplateRule>.unmodifiable(endpointTemplates),
      normalizeDynamicPathSegments: normalizeDynamicPathSegments,
      includeSanitizedResponseBody: includeSanitizedResponseBody,
      maxQueueSize: maxQueueSize < 0 ? 0 : maxQueueSize,
      maxRetryAttempts: maxRetryAttempts < 0 ? 0 : maxRetryAttempts,
      initialRetryDelay: initialRetryDelay,
      maxRetryDelay: maxRetryDelay,
      retryJitterFactor: retryJitterFactor < 0.0
          ? 0.0
          : (retryJitterFactor > 1.0 ? 1.0 : retryJitterFactor),
      maxEventRetention: maxEventRetention,
      autoScheduleRetries: autoScheduleRetries,
      persistenceDirectoryPath: persistenceDirectoryPath?.trim(),
      queueStore: queueStore,
      customMessageScrubber: customMessageScrubber,
      onDebugLog: onDebugLog,
    );
  }

  const ApiAlertConfig._internal({
    required this.baseUrl,
    required this.appId,
    required this.integrationKey,
    required this.platform,
    required this.language,
    required this.appVersion,
    required this.enabled,
    required this.allowInsecureHttp,
    required this.timeout,
    required this.reportClientErrors,
    required this.reportServerErrors,
    required this.reportRateLimitErrors,
    required this.reportNetworkAndTimeoutErrors,
    required this.reportCancelledRequests,
    required this.includedStatusCodes,
    required this.ignoredStatusCodes,
    required this.ignoredEndpointPatterns,
    required this.endpointTemplates,
    required this.normalizeDynamicPathSegments,
    required this.includeSanitizedResponseBody,
    required this.maxQueueSize,
    required this.maxRetryAttempts,
    required this.initialRetryDelay,
    required this.maxRetryDelay,
    required this.retryJitterFactor,
    required this.maxEventRetention,
    required this.autoScheduleRetries,
    required this.persistenceDirectoryPath,
    required this.queueStore,
    required this.customMessageScrubber,
    required this.onDebugLog,
  });

  /// Regex matching the permanent `app_id` format enforced by `AppIdGeneratorService::REGEX_PATTERN`.
  static final RegExp appIdPattern = RegExp(r'^app_[a-f0-9]{8,24}$');

  /// Base URL of the apiissues.com API.
  ///
  /// Defaults to [defaultBaseUrl] (`https://apiissues.com`). Override only for
  /// staging or local mock servers.
  final String baseUrl;

  /// Permanent application ID (e.g. `app_00000000` or 16-hex `app_0000000000000001`).
  final String appId;

  /// Scoped integration secret sent via the `X-App-Integration-Key` header.
  final String integrationKey;

  /// Target platform reported with every event (`flutter`, `android`, `ios`, or `web`).
  final ApiAlertPlatform platform;

  /// BCP-47 language tag reported with every event (e.g. `en`, `en-US`, `ur-PK`).
  ///
  /// When omitted at initialize time, the SDK uses the device/browser locale.
  /// Pass an explicit value to override (e.g. your app's selected UI language).
  final String language;

  /// Optional application release version (e.g. `'1.0.0'`).
  final String? appVersion;

  /// Initial master switch to enable or disable error reporting.
  final bool enabled;

  /// Whether plain `http://` URLs are allowed for non-localhost servers (e.g. LAN testing).
  ///
  /// Note: `localhost`, `127.0.0.1`, `::1`, and Android emulator `10.0.2.2` are
  /// always permitted to use `http://` during local development.
  final bool allowInsecureHttp;

  /// HTTP timeout for transmitting telemetry events to the backend.
  final Duration timeout;

  /// Whether all HTTP `400..499` client error responses should be reported automatically.
  ///
  /// Defaults to `false` so standard client validation/auth responses (`400`, `401`, `404`)
  /// do not flood operational alerts unless explicitly enabled.
  final bool reportClientErrors;

  /// Whether HTTP `500..599` server error responses should be reported automatically.
  ///
  /// Defaults to `true`.
  final bool reportServerErrors;

  /// Whether HTTP `429` (`Too Many Requests`) responses should be reported automatically.
  ///
  /// Defaults to `true`.
  final bool reportRateLimitErrors;

  /// Whether socket, DNS, TLS, and timeout exceptions should be reported automatically.
  final bool reportNetworkAndTimeoutErrors;

  /// Whether explicitly cancelled requests (e.g. Dio `CancelToken`) should be reported.
  final bool reportCancelledRequests;

  /// Additional specific HTTP status codes to report even when [reportClientErrors] is `false`
  /// (for example `{401, 403}` if monitoring auth gateway regressions).
  final Set<int> includedStatusCodes;

  /// Specific HTTP status codes to ignore even when [reportServerErrors] or [reportClientErrors] is `true`.
  final Set<int> ignoredStatusCodes;

  /// Endpoint regex patterns that should never be reported.
  final List<RegExp> ignoredEndpointPatterns;

  /// Optional developer-configured route templates applied before dynamic segment replacement.
  final List<EndpointTemplateRule> endpointTemplates;

  /// Whether dynamic path segments (UUIDs, numeric IDs, emails, tokens) should be
  /// replaced with placeholders (`:uuid`, `:id`, `:email`, `:token`).
  final bool normalizeDynamicPathSegments;

  /// Whether HTTP interceptors may include a sanitized snippet of the response body
  /// in `error_message`.
  ///
  /// Defaults to `false` so generic HTTP status descriptions (`HTTP 500 Internal Server Error`)
  /// are reported without risking server response body leakage.
  final bool includeSanitizedResponseBody;

  /// Maximum number of failed telemetry events retained in the offline queue.
  final int maxQueueSize;

  /// Maximum retry attempts per buffered event before discarding.
  final int maxRetryAttempts;

  /// Initial delay for the first exponential-backoff retry attempt.
  final Duration initialRetryDelay;

  /// Maximum delay between retry attempts.
  final Duration maxRetryDelay;

  /// Jitter factor (`0.0 .. 1.0`) applied to exponential backoff delays.
  final double retryJitterFactor;

  /// Maximum age of a queued offline event before it is pruned.
  final Duration maxEventRetention;

  /// Whether the SDK automatically schedules bounded one-shot retry timers for
  /// buffered events.
  final bool autoScheduleRetries;

  /// Optional filesystem directory path where offline events are persisted across
  /// app restarts (`FileEventQueueStore`).
  final String? persistenceDirectoryPath;

  /// Optional injectable [EventQueueStore] for custom persistence or testing.
  final EventQueueStore? queueStore;

  /// Optional callback to scrub application-specific sensitive patterns from error messages.
  final String Function(String)? customMessageScrubber;

  /// Optional diagnostic callback invoked on internal SDK events.
  final ApiAlertDebugLogCallback? onDebugLog;

  /// Full ingestion URL (`{baseUrl}/api/v1/events/errors`).
  Uri get ingestionUri => Uri.parse('$baseUrl/api/v1/events/errors');

  /// Determines whether an HTTP response with [statusCode] should be reported.
  ///
  /// Evaluation order:
  /// 1. Status codes outside `400..599` are never reported (`false`).
  /// 2. Status codes in [ignoredStatusCodes] are never reported (`false`).
  /// 3. Status codes in [includedStatusCodes] are always reported (`true`).
  /// 4. HTTP `429` is reported when [reportRateLimitErrors] is `true`.
  /// 5. HTTP `500..599` is reported when [reportServerErrors] is `true`.
  /// 6. HTTP `400..499` is reported when [reportClientErrors] is `true`.
  bool shouldReportStatusCode(int statusCode) {
    if (statusCode < 400 || statusCode > 599) {
      return false;
    }
    if (ignoredStatusCodes.contains(statusCode)) {
      return false;
    }
    if (includedStatusCodes.contains(statusCode)) {
      return true;
    }
    if (statusCode == 429) {
      return reportRateLimitErrors || reportClientErrors;
    }
    if (statusCode >= 500 && statusCode <= 599) {
      return reportServerErrors;
    }
    if (statusCode >= 400 && statusCode <= 499) {
      return reportClientErrors;
    }
    return false;
  }

  /// Determines whether [endpointPath] matches any user-configured ignore pattern.
  bool isEndpointIgnored(String endpointPath) {
    for (final pattern in ignoredEndpointPatterns) {
      if (pattern.hasMatch(endpointPath)) {
        return true;
      }
    }
    return false;
  }

  static String _normalizeAndValidateBaseUrl(
    String rawUrl, {
    required bool allowInsecureHttp,
  }) {
    final trimmed = rawUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) {
      throw ArgumentError.value(
        rawUrl,
        'baseUrl',
        'apiissues.com baseUrl cannot be empty.',
      );
    }

    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw ArgumentError.value(
        rawUrl,
        'baseUrl',
        'Enter a valid baseUrl including scheme and host (e.g. https://alerts.example.com).',
      );
    }

    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') {
      throw ArgumentError.value(
        rawUrl,
        'baseUrl',
        'baseUrl must use https:// (or http:// for localhost/emulator development).',
      );
    }

    final host = uri.host.toLowerCase();
    final isLocalDevHost = host == 'localhost' ||
        host == '127.0.0.1' ||
        host == '::1' ||
        host == '[::1]' ||
        host == '10.0.2.2';

    if (scheme == 'http' && !isLocalDevHost && !allowInsecureHttp) {
      throw ArgumentError.value(
        rawUrl,
        'baseUrl',
        'Insecure http:// connections to remote servers are rejected by default. '
        'Use https:// for production servers, or set allowInsecureHttp: true for LAN testing.',
      );
    }

    var cleanBase = trimmed;
    if (cleanBase.toLowerCase().endsWith('/api/v1/events/errors')) {
      cleanBase = cleanBase.substring(
        0,
        cleanBase.length - '/api/v1/events/errors'.length,
      );
    } else if (cleanBase.toLowerCase().endsWith('/api/v1/error-events')) {
      cleanBase = cleanBase.substring(
        0,
        cleanBase.length - '/api/v1/error-events'.length,
      );
    } else if (cleanBase.toLowerCase().endsWith('/api/v1')) {
      cleanBase = cleanBase.substring(0, cleanBase.length - '/api/v1'.length);
    }

    return cleanBase.replaceAll(RegExp(r'/+$'), '');
  }

  static String _validateAppId(String rawAppId) {
    final trimmed = rawAppId.trim();
    if (!appIdPattern.hasMatch(trimmed)) {
      throw ArgumentError.value(
        rawAppId,
        'appId',
        'appId must match ^app_[a-f0-9]{8,24}\$ (e.g. app_00000000).',
      );
    }
    return trimmed;
  }

  static String _validateIntegrationKey(String rawKey) {
    final trimmed = rawKey.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(
        rawKey,
        'integrationKey',
        'integrationKey (X-App-Integration-Key) cannot be empty.',
      );
    }
    return trimmed;
  }
}

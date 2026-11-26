import 'dart:math';

/// Computes bounded exponential backoff delays with jitter and parses HTTP
/// `Retry-After` headers for HTTP `429` and `503` responses.
class RetryScheduler {
  RetryScheduler({
    this.initialDelay = const Duration(seconds: 2),
    this.maxDelay = const Duration(minutes: 5),
    this.jitterFactor = 0.25,
    Random? random,
  }) : _random = random ?? Random();

  /// Base delay for the first retry attempt (attempt == 1).
  final Duration initialDelay;

  /// Upper bound on any computed backoff or `Retry-After` delay.
  final Duration maxDelay;

  /// Jitter ratio (`0.0 .. 1.0`) applied symmetrically around the exponential delay
  /// to prevent thundering-herd retry spikes across mobile clients.
  final double jitterFactor;

  final Random _random;

  static const Map<String, int> _monthIndex = <String, int>{
    'jan': 1,
    'feb': 2,
    'mar': 3,
    'apr': 4,
    'may': 5,
    'jun': 6,
    'jul': 7,
    'aug': 8,
    'sep': 9,
    'oct': 10,
    'nov': 11,
    'dec': 12,
  };

  /// RFC 1123 / IMF-fixdate: `Wed, 21 Oct 2026 07:28:00 GMT`
  static final RegExp _httpDateRegex = RegExp(
    r'^[A-Za-z]{3},\s+(\d{1,2})\s+([A-Za-z]{3})\s+(\d{4})\s+'
    r'(\d{2}):(\d{2}):(\d{2})\s+GMT$',
    caseSensitive: false,
  );

  /// Computes the delay before the next retry attempt (`attempt` is 1-based).
  ///
  /// If [serverRetryAfterSeconds] is provided (e.g. from an HTTP `429` or `503`
  /// response), the scheduler honors the server-requested delay (clamped to
  /// [maxDelay]) and adds a small positive jitter (`0..500ms`) to avoid
  /// synchronized bursts.
  Duration computeNextDelay({
    required int attempt,
    int? serverRetryAfterSeconds,
  }) {
    final safeAttempt = attempt < 1 ? 1 : (attempt > 20 ? 20 : attempt);
    final maxMs = maxDelay.inMilliseconds <= 0 ? 300000 : maxDelay.inMilliseconds;
    final baseMs = initialDelay.inMilliseconds <= 0
        ? 1000
        : initialDelay.inMilliseconds;

    // 1. Compute exponential backoff: base * 2^(attempt - 1)
    final multiplier = 1 << (safeAttempt - 1);
    final rawExponentialMs = baseMs * multiplier;
    final clampedExponentialMs =
        rawExponentialMs > maxMs ? maxMs : rawExponentialMs;

    // 2. Apply jitter around exponential delay
    final clampedJitter =
        jitterFactor < 0.0 ? 0.0 : (jitterFactor > 1.0 ? 1.0 : jitterFactor);
    var jitteredMs = clampedExponentialMs;
    if (clampedJitter > 0.0) {
      // Random factor in [1 - jitterFactor, 1 + jitterFactor]
      final delta = (_random.nextDouble() * 2.0 - 1.0) * clampedJitter;
      jitteredMs = (clampedExponentialMs * (1.0 + delta)).round();
    }

    // 3. Respect valid Retry-After when returned by HTTP 429 or 503
    if (serverRetryAfterSeconds != null && serverRetryAfterSeconds > 0) {
      final serverMs = serverRetryAfterSeconds * 1000;
      final smallJitterMs =
          clampedJitter > 0.0 ? _random.nextInt(500) : 0;
      final honoredMs = serverMs + smallJitterMs;
      final chosenMs = honoredMs > jitteredMs ? honoredMs : jitteredMs;
      return Duration(milliseconds: chosenMs > maxMs ? maxMs : chosenMs);
    }

    final boundedMs =
        jitteredMs < 100 ? 100 : (jitteredMs > maxMs ? maxMs : jitteredMs);
    return Duration(milliseconds: boundedMs);
  }

  /// Parses an HTTP `Retry-After` header value (either delta-seconds like `"30"`
  /// or an HTTP-date string like `"Wed, 21 Oct 2026 07:28:00 GMT"`) into whole
  /// seconds.
  ///
  /// Returns `null` if [headerValue] is null, malformed, or in the past.
  ///
  /// Uses a pure-Dart HTTP-date parser (no `dart:io`) so this works on Flutter Web.
  static int? parseRetryAfterHeader(
    String? headerValue, {
    DateTime? nowUtc,
  }) {
    if (headerValue == null) {
      return null;
    }
    final trimmed = headerValue.trim();
    if (trimmed.isEmpty) {
      return null;
    }

    final seconds = int.tryParse(trimmed);
    if (seconds != null) {
      return seconds >= 0 ? seconds : null;
    }

    final parsedDate = _tryParseHttpDate(trimmed);
    if (parsedDate == null) {
      return null;
    }

    final reference = (nowUtc ?? DateTime.now().toUtc()).toUtc();
    final diffSeconds = parsedDate.difference(reference).inSeconds;
    return diffSeconds > 0 ? diffSeconds : 0;
  }

  /// Parses IMF-fixdate / RFC 1123 GMT timestamps without `dart:io` `HttpDate`.
  static DateTime? _tryParseHttpDate(String value) {
    final match = _httpDateRegex.firstMatch(value.trim());
    if (match == null) {
      return null;
    }

    final day = int.tryParse(match.group(1)!);
    final month = _monthIndex[match.group(2)!.toLowerCase()];
    final year = int.tryParse(match.group(3)!);
    final hour = int.tryParse(match.group(4)!);
    final minute = int.tryParse(match.group(5)!);
    final second = int.tryParse(match.group(6)!);

    if (day == null ||
        month == null ||
        year == null ||
        hour == null ||
        minute == null ||
        second == null) {
      return null;
    }

    try {
      return DateTime.utc(year, month, day, hour, minute, second);
    } catch (_) {
      return null;
    }
  }
}

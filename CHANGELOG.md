# Changelog

All notable changes to the `apiissues` package are documented in this file.

## 1.0.0

Initial public release of the apiissues.com Flutter / Dart SDK.

### Added
- Package structure with `ApiAlert`, `ApiAlertConfig`, `ApiAlertHttpClient`, `ApiAlertDioInterceptor`, `PayloadSanitizer`, and Express `POST /api/v1/events/errors` contract support.
- **Default production `baseUrl`**: `https://apiissues.com` — callers only need `appId` + `integrationKey`.
- **Auto platform detection**: when `platform` is omitted, the SDK reports `android` / `ios` / `web` (or `flutter`) automatically.
- **Auto language detection**: when `language` is omitted, the SDK uses the device/browser locale; callers can still override (e.g. app UI language).
- **Flutter Web support**: remove hard `dart:io` dependency from the public SDK path.
  - `RetryScheduler` parses HTTP-date `Retry-After` values with a pure-Dart parser.
  - `FileEventQueueStore` is conditional (`dart.library.io`); on web it falls back to an in-memory queue.
  - `ApiAlertPlatform.web` is accepted by the backend contract.
- **Persistent Offline Event Queue (`EventQueueStore`, `FileEventQueueStore`, `InMemoryEventQueueStore`)**:
  - Atomic write-then-rename JSON file storage (`api_alert_event_queue_v1.json`) that survives application termination and cold restarts on Flutter Android and iOS.
  - Concurrency-safe I/O serialized via `AsyncLock`.
  - Automatic recovery from corrupted storage files without crashing the host application.
  - Configurable `maxEventRetention` (defaults to 7 days, bounded by the backend's 30-day retention rule).
  - Guarantees `integrationKey` credentials are never persisted to disk.
- **Automatic Exponential-Backoff Retry Scheduler (`RetryScheduler`)**:
  - Bounded exponential backoff (`initialRetryDelay * 2^(attempt - 1)` capped at `maxRetryDelay`) with configurable jitter (`retryJitterFactor`) to prevent synchronized retry storms.
  - Parses and honors both JSON `retry_after_seconds` and HTTP `Retry-After` headers (delta-seconds and HTTP-date formats) on HTTP `429` and `503` responses.
  - Single-flight flush synchronization (`AsyncLock`) and bounded one-shot `Timer` scheduling with `onConnectivityRestored()` hook.
- **Endpoint Template Rules & Dynamic Path Segment Sanitization**:
  - Added `EndpointTemplateRule` support and automatic dynamic segment replacement (`:uuid`, `:id`, `:email`, `:token`) in `PayloadSanitizer.sanitizeEndpoint`.
- **Runtime Enable/Disable Controls**:
  - Added `ApiAlert.instance.setEnabled(bool)` and `ApiAlert.instance.isEnabled`.
- Include required backend field `language` (BCP-47) on every ingested error event.
- Omit null optional payload keys (`status_code`, `app_version`, `duration_ms`).
- Emit second-precision UTC ISO-8601 timestamps (`…Z`).
- Recognize `web` as a valid `platform` wire value.
- **Dio Interceptor Status-Code Filtering (`ApiAlertDioInterceptor`)**:
  - `onError` enforces the same `shouldReportStatusCode()` policy as `onResponse`.
  - Default status-code policy reports HTTP `5xx` (`500..599`) and `429` while excluding standard HTTP `4xx` responses (`400`, `401`, `403`, `404`) unless explicitly enabled via `reportClientErrors: true` or `includedStatusCodes`.
- **Default Response Body Privacy**:
  - `ApiAlertHttpClient` and `ApiAlertDioInterceptor` report generic HTTP status descriptions rather than raw response bodies unless `includeSanitizedResponseBody: true` is configured.

### Docs
- README quick start (`appId` + `integrationKey` only).
- Demo app under `example/`.

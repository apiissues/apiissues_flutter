import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:apiissues/apiissues.dart';
import 'package:dio/dio.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  group('1. Dio Interceptor Filtering (onError & onResponse)', () {
    test(
      'default policy reports 429, 500, and 503 while ignoring 400, 401, 403, and 404 in standard Dio onError',
      () async {
        final reportedStatusCodes = <int?>[];

        final mockIngestionClient = MockClient((http.Request request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          reportedStatusCodes.add(body['status_code'] as int?);
          return http.Response('{"status":"accepted"}', 201);
        });

        final alert = ApiAlert.initialize(
          baseUrl: 'https://alerts.example.com',
          appId: 'app_00000000',
          integrationKey: 'ak_test_example_demo_key',
          autoScheduleRetries: false,
          transportHttpClient: mockIngestionClient,
        );

        final interceptor = ApiAlertDioInterceptor(alertClient: alert);
        final statusCodesToTest = <int>[400, 401, 403, 404, 429, 500, 503];

        for (final code in statusCodesToTest) {
          final reqOptions = RequestOptions(
            path: 'https://api.example.com/v1/resource',
            method: 'GET',
          );
          interceptor.onRequest(reqOptions, RequestInterceptorHandler());

          final dioError = DioException.badResponse(
            statusCode: code,
            requestOptions: reqOptions,
            response: Response<dynamic>(
              requestOptions: reqOptions,
              statusCode: code,
              data: <String, String>{'message': 'Secret body for $code'},
            ),
          );

          final errHandler = _CapturingErrorInterceptorHandler();
          interceptor.onError(dioError, errHandler);
          expect(errHandler.forwardedError, same(dioError));
        }

        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(reportedStatusCodes, equals(<int?>[429, 500, 503]));
        alert.dispose();
      },
    );

    test(
      'applies identical shouldReportStatusCode rules in onResponse when custom validateStatus allows 4xx/5xx',
      () async {
        final reportedStatusCodes = <int?>[];

        final mockIngestionClient = MockClient((http.Request request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          reportedStatusCodes.add(body['status_code'] as int?);
          return http.Response('{"status":"accepted"}', 201);
        });

        final alert = ApiAlert.initialize(
          baseUrl: 'https://alerts.example.com',
          appId: 'app_00000000',
          integrationKey: 'ak_test_example_demo_key',
          includedStatusCodes: const <int>{401}, // Explicitly opt-in to 401
          ignoredStatusCodes: const <int>{503}, // Explicitly ignore 503
          autoScheduleRetries: false,
          transportHttpClient: mockIngestionClient,
        );

        final interceptor = ApiAlertDioInterceptor(alertClient: alert);
        final statusCodesToTest = <int>[400, 401, 403, 404, 429, 500, 503];

        for (final code in statusCodesToTest) {
          final reqOptions = RequestOptions(
            path: 'https://api.example.com/v1/resource',
            method: 'POST',
          );
          interceptor.onRequest(reqOptions, RequestInterceptorHandler());

          final response = Response<dynamic>(
            requestOptions: reqOptions,
            statusCode: code,
          );
          final respHandler = _CapturingResponseInterceptorHandler();
          interceptor.onResponse(response, respHandler);
          expect(respHandler.forwardedResponse, same(response));
        }

        await Future<void>.delayed(const Duration(milliseconds: 40));

        // 401 (included), 429 (rate-limit default), 500 (5xx default); 503 ignored
        expect(reportedStatusCodes, equals(<int?>[401, 429, 500]));
        alert.dispose();
      },
    );

    test(
      'prevents duplicate reporting if both onResponse and onError fire for the same RequestOptions and excludes cancelled requests by default',
      () async {
        final reportedEvents = <Map<String, dynamic>>[];

        final mockIngestionClient = MockClient((http.Request request) async {
          reportedEvents.add(jsonDecode(request.body) as Map<String, dynamic>);
          return http.Response('{"status":"accepted"}', 201);
        });

        final alert = ApiAlert.initialize(
          baseUrl: 'https://alerts.example.com',
          appId: 'app_00000000',
          integrationKey: 'ak_test_example_demo_key',
          autoScheduleRetries: false,
          transportHttpClient: mockIngestionClient,
        );

        final interceptor = ApiAlertDioInterceptor(alertClient: alert);

        // 1. Trigger onResponse then onError with the same RequestOptions
        final sharedOptions = RequestOptions(
          path: 'https://api.example.com/v1/orders',
          method: 'POST',
        );
        final response500 = Response<dynamic>(
          requestOptions: sharedOptions,
          statusCode: 500,
        );
        interceptor.onResponse(response500, _CapturingResponseInterceptorHandler());
        interceptor.onError(
          DioException.badResponse(
            statusCode: 500,
            requestOptions: sharedOptions,
            response: response500,
          ),
          _CapturingErrorInterceptorHandler(),
        );

        // 2. Trigger cancelled request (should be ignored by default)
        final cancelOptions = RequestOptions(
          path: 'https://api.example.com/v1/cancelled',
          method: 'GET',
        );
        interceptor.onError(
          DioException.requestCancelled(
            requestOptions: cancelOptions,
            reason: 'User navigated away',
          ),
          _CapturingErrorInterceptorHandler(),
        );

        // 3. Trigger network timeout with null status code (should be reported)
        final timeoutOptions = RequestOptions(
          path: 'https://api.example.com/v1/timeout',
          method: 'GET',
        );
        interceptor.onError(
          DioException.connectionTimeout(
            timeout: const Duration(seconds: 5),
            requestOptions: timeoutOptions,
          ),
          _CapturingErrorInterceptorHandler(),
        );

        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(reportedEvents, hasLength(2));
        expect(reportedEvents[0]['endpoint'], equals('/v1/orders'));
        expect(reportedEvents[0]['status_code'], equals(500));
        expect(reportedEvents[1]['endpoint'], equals('/v1/timeout'));
        expect(reportedEvents[1]['status_code'], isNull);
        expect(reportedEvents[1]['error_type'], equals('TIMEOUT'));

        alert.dispose();
      },
    );
  });

  group('2. package:http Monitoring (ApiAlertHttpClient)', () {
    test(
      'reports 500 and 429 with generic status message while ignoring 404 and preserving full response body for caller',
      () async {
        final reportedPayloads = <Map<String, dynamic>>[];

        final mockIngestionClient = MockClient((http.Request request) async {
          reportedPayloads.add(
            jsonDecode(request.body) as Map<String, dynamic>,
          );
          return http.Response('{"status":"accepted"}', 201);
        });

        final alert = ApiAlert.initialize(
          baseUrl: 'https://alerts.example.com',
          appId: 'app_00000000',
          integrationKey: 'ak_test_example_demo_key',
          autoScheduleRetries: false,
          transportHttpClient: mockIngestionClient,
        );

        final mockUpstreamClient = MockClient((http.Request request) async {
          if (request.url.path.endsWith('/not-found')) {
            return http.Response('{"detail":"Private user 404 body"}', 404);
          }
          return http.Response(
            '{"secret_stack_trace":"Sensitive internal SQL query"}',
            500,
            reasonPhrase: 'Internal Server Error',
          );
        });

        final client = ApiAlertHttpClient(
          innerClient: mockUpstreamClient,
          alertClient: alert,
        );

        final res404 = await client.get(
          Uri.parse('https://api.example.com/v1/not-found'),
        );
        expect(res404.statusCode, equals(404));
        expect(res404.body, equals('{"detail":"Private user 404 body"}'));

        final res500 = await client.post(
          Uri.parse('https://api.example.com/v1/charge?api_key=sec_99'),
        );
        expect(res500.statusCode, equals(500));
        expect(
          res500.body,
          equals('{"secret_stack_trace":"Sensitive internal SQL query"}'),
        );

        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(reportedPayloads, hasLength(1));
        expect(reportedPayloads.first['endpoint'], equals('/v1/charge'));
        expect(reportedPayloads.first['status_code'], equals(500));
        // Generic status message is used by default - raw server response body is never leaked
        expect(
          reportedPayloads.first['error_message'],
          equals('HTTP 500 Internal Server Error'),
        );

        client.close();
        alert.dispose();
      },
    );
  });

  group('3. Strengthened Privacy Sanitization', () {
    test(
      'strips query strings, applies endpoint templates, and replaces UUIDs, numeric IDs, emails, and tokens in paths',
      () {
        final templates = <EndpointTemplateRule>[
          EndpointTemplateRule(
            pattern: RegExp(r'^/api/v1/orgs/[^/]+/projects/[^/]+$'),
            replacement: '/api/v1/orgs/:orgId/projects/:projectId',
          ),
        ];

        expect(
          PayloadSanitizer.sanitizeEndpoint(
            'https://api.example.com/api/v1/orgs/acme-corp/projects/proj_alpha?token=xyz#top',
            endpointTemplates: templates,
          ),
          equals('/api/v1/orgs/:orgId/projects/:projectId'),
        );

        expect(
          PayloadSanitizer.sanitizeEndpoint(
            'https://api.example.com/api/v1/users/550e8400-e29b-41d4-a716-446655440000/orders/98412/profile/alice@example.com',
          ),
          equals('/api/v1/users/:uuid/orders/:id/profile/:email'),
        );

        expect(
          PayloadSanitizer.sanitizeEndpoint(
            '/api/v2/customers/usr_98a7b6c5/sessions/65f1a9c0e4b0a1d2c3f4e5a6',
          ),
          equals('/api/v2/customers/:id/sessions/:id'),
        );
      },
    );

    test(
      'redacts Bearer tokens, Basic auth, JWTs, emails, UUIDs, passwords, cookies, and URL credentials from error messages',
      () {
        const raw =
            'SocketException on https://admin:hunter2@api.example.com/v1/auth?access_token=tok_123 '
            'for user bob@company.org (id 123e4567-e89b-12d3-a456-426614174000) '
            'with Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxIn0.sig '
            'password="mySuperSecretPassword" cookie=sid_998877';

        final sanitized = PayloadSanitizer.sanitizeErrorMessage(raw);

        expect(sanitized, isNot(contains('hunter2')));
        expect(sanitized, isNot(contains('tok_123')));
        expect(sanitized, isNot(contains('bob@company.org')));
        expect(
          sanitized,
          isNot(contains('123e4567-e89b-12d3-a456-426614174000')),
        );
        expect(sanitized, isNot(contains('eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9')));
        expect(sanitized, isNot(contains('mySuperSecretPassword')));
        expect(sanitized, isNot(contains('sid_998877')));

        expect(sanitized, contains('[REDACTED_EMAIL]'));
        expect(sanitized, contains('[REDACTED_UUID]'));
        // Authorization: Bearer <jwt> is scrubbed via Bearer + key-value rules;
        // leftover placeholders are [REDACTED], never the raw token.
        expect(sanitized, contains('[REDACTED]'));
        expect(sanitized, isNot(contains('Bearer eyJ')));
      },
    );

    test('redacts standalone Bearer access tokens from error messages', () {
      final sanitized = PayloadSanitizer.sanitizeErrorMessage(
        'upstream failed with Bearer tok_live_abc123XYZ',
      );

      expect(sanitized, contains('Bearer [REDACTED]'));
      expect(sanitized, isNot(contains('tok_live_abc123XYZ')));
    });

    test('redacts standalone JWT strings from error messages', () {
      const jwt =
          'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxIn0.signature';
      final sanitized = PayloadSanitizer.sanitizeErrorMessage(
        'token leaked: $jwt',
      );

      expect(sanitized, contains('[REDACTED_JWT]'));
      expect(sanitized, isNot(contains(jwt)));
    });
  });

  group('13. Initialize Defaults & Ingestion Payload Contract', () {
    test(
      'defaults baseUrl to apiissues.com and auto-fills platform + language',
      () {
        final alert = ApiAlert.initialize(
          appId: 'app_00000000',
          integrationKey: 'ak_test_example_demo_key',
          autoScheduleRetries: false,
          transportHttpClient: MockClient(
            (_) async => http.Response('{"status":"accepted"}', 201),
          ),
        );

        expect(alert.config.baseUrl, equals(ApiAlertConfig.defaultBaseUrl));
        expect(
          alert.config.baseUrl,
          equals('https://apiissues.com'),
        );
        expect(alert.config.platform, isNotNull);
        expect(alert.config.language, isNot(isEmpty));

        alert.dispose();
      },
    );

    test(
      'honors explicit platform and language overrides',
      () {
        final alert = ApiAlert.initialize(
          appId: 'app_00000000',
          integrationKey: 'ak_test_example_demo_key',
          platform: ApiAlertPlatform.web,
          language: 'ur-PK',
          autoScheduleRetries: false,
          transportHttpClient: MockClient(
            (_) async => http.Response('{"status":"accepted"}', 201),
          ),
        );

        expect(alert.config.platform, equals(ApiAlertPlatform.web));
        expect(alert.config.language, equals('ur-PK'));

        alert.dispose();
      },
    );

    test(
      'ingestion body includes app_id, language, platform and omits status_code on network failures',
      () async {
        final reportedPayloads = <Map<String, dynamic>>[];

        final mockIngestionClient = MockClient((http.Request request) async {
          reportedPayloads.add(
            jsonDecode(request.body) as Map<String, dynamic>,
          );
          expect(
            request.headers['x-app-integration-key'],
            equals('ak_test_example_demo_key'),
          );
          expect(request.url.path, equals('/api/v1/events/errors'));
          return http.Response('{"status":"accepted"}', 201);
        });

        final alert = ApiAlert.initialize(
          appId: 'app_00000000',
          integrationKey: 'ak_test_example_demo_key',
          platform: ApiAlertPlatform.android,
          language: 'en',
          autoScheduleRetries: false,
          transportHttpClient: mockIngestionClient,
        );

        await alert.reportFailure(
          endpoint: '/api/v1/orders',
          method: 'GET',
          statusCode: null,
          errorType: 'NETWORK_ERROR',
          errorMessage: 'SocketException: Failed host lookup',
        );

        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(reportedPayloads, hasLength(1));
        final body = reportedPayloads.first;
        expect(body['app_id'], equals('app_00000000'));
        expect(body['language'], equals('en'));
        expect(body['platform'], equals('android'));
        expect(body['endpoint'], equals('/api/v1/orders'));
        expect(body['method'], equals('GET'));
        expect(body['error_type'], equals('NETWORK_ERROR'));
        expect(body.containsKey('status_code'), isFalse);
        expect(body['event_id'], isA<String>());
        expect(body['timestamp'], isA<String>());

        alert.dispose();
      },
    );

    test(
      'ApiErrorEvent.toJson omits null status_code / app_version / duration_ms',
      () {
        final event = ApiErrorEvent(
          appId: 'app_00000000',
          endpoint: '/api/v1/ping',
          method: 'GET',
          statusCode: null,
          errorType: 'TIMEOUT',
          errorMessage: 'Timed out',
          platform: ApiAlertPlatform.ios,
          language: 'en-US',
        );

        final json = event.toJson();
        expect(json.containsKey('status_code'), isFalse);
        expect(json.containsKey('app_version'), isFalse);
        expect(json.containsKey('duration_ms'), isFalse);
        expect(json['platform'], equals('ios'));
        expect(json['language'], equals('en-US'));
        expect(json['app_id'], equals('app_00000000'));
      },
    );
  });

  group('4 & 8. Persistent Offline Queue Recovery & Event ID Stability', () {
    test(
      'persists offline events to disk without credentials, recovers from restart, and preserves original event_id',
      () async {
        final tempDir =
            await Directory.systemTemp.createTemp('api_alert_persist_test_');
        final queueFilePath =
            '${tempDir.path}${Platform.pathSeparator}api_alert_event_queue_v1.json';

        // Phase 1: Backend is offline; report an error and verify disk persistence
        final failingTransport = MockClient((http.Request request) async {
          throw const SocketException('No internet connection');
        });

        final alert1 = ApiAlert.initialize(
          baseUrl: 'https://alerts.example.com',
          appId: 'app_00000000',
          integrationKey: 'ak_test_example_secret_do_not_persist',
          persistenceDirectoryPath: tempDir.path,
          autoScheduleRetries: false,
          transportHttpClient: failingTransport,
        );
        await alert1.ensureInitialized();

        final offlineResult = await alert1.reportFailure(
          endpoint: '/api/v1/orders/99182/confirm',
          method: 'POST',
          statusCode: 503,
          errorMessage: 'Upstream order service offline',
          durationMs: 950,
        );

        expect(
          offlineResult.status,
          equals(ApiAlertDeliveryStatus.bufferedForRetry),
        );
        final originalEventId = offlineResult.eventId!;
        expect(alert1.pendingRetryCount, equals(1));

        // Inspect raw file on disk to guarantee credentials are NEVER stored
        final diskFile = File(queueFilePath);
        expect(await diskFile.exists(), isTrue);
        final rawDiskJson = await diskFile.readAsString();
        expect(
          rawDiskJson,
          isNot(contains('ak_test_example_secret_do_not_persist')),
        );
        expect(rawDiskJson, contains(originalEventId));

        // Simulate process termination
        alert1.dispose();

        // Phase 2: Cold restart with backend online; verify event recovery & identical event_id
        final deliveredPayloads = <Map<String, dynamic>>[];
        final onlineTransport = MockClient((http.Request request) async {
          deliveredPayloads.add(
            jsonDecode(request.body) as Map<String, dynamic>,
          );
          return http.Response('{"status":"accepted"}', 201);
        });

        final alert2 = ApiAlert.initialize(
          baseUrl: 'https://alerts.example.com',
          appId: 'app_00000000',
          integrationKey: 'ak_test_example_secret_do_not_persist',
          persistenceDirectoryPath: tempDir.path,
          autoScheduleRetries: false,
          transportHttpClient: onlineTransport,
        );
        await alert2.ensureInitialized();
        expect(alert2.pendingRetryCount, equals(1));

        final flushed = await alert2.flushPendingEvents();
        expect(flushed, equals(1));
        expect(alert2.pendingRetryCount, equals(0));
        expect(deliveredPayloads, hasLength(1));
        expect(deliveredPayloads.first['event_id'], equals(originalEventId));
        expect(
          deliveredPayloads.first['endpoint'],
          equals('/api/v1/orders/:id/confirm'),
        );

        alert2.dispose();
        await tempDir.delete(recursive: true);
      },
    );

    test('recovers safely from corrupted persistent queue file without throwing', () async {
      final tempDir =
          await Directory.systemTemp.createTemp('api_alert_corrupt_test_');
      final store = FileEventQueueStore.inDirectory(tempDir.path);
      await File(store.filePath).writeAsString('{corrupted_json_payload:::');

      final loaded = await store.loadEvents();
      expect(loaded, isEmpty);

      await tempDir.delete(recursive: true);
    });
  });

  group('5 & 6. Retry Backoff, Jitter & Retry-After Handling', () {
    test('computes exponential backoff with jitter capped at maxDelay', () {
      final scheduler = RetryScheduler(
        initialDelay: const Duration(seconds: 2),
        maxDelay: const Duration(seconds: 20),
        jitterFactor: 0.2,
        random: Random(42),
      );

      final d1 = scheduler.computeNextDelay(attempt: 1); // ~2s ± 20% (1600..2400ms)
      final d2 = scheduler.computeNextDelay(attempt: 2); // ~4s ± 20% (3200..4800ms)
      final d3 = scheduler.computeNextDelay(attempt: 3); // ~8s ± 20% (6400..9600ms)
      final d10 = scheduler.computeNextDelay(attempt: 10); // Capped at 20s

      expect(d1.inMilliseconds, inInclusiveRange(1600, 2400));
      expect(d2.inMilliseconds, inInclusiveRange(3200, 4800));
      expect(d3.inMilliseconds, inInclusiveRange(6400, 9600));
      expect(d10.inMilliseconds, lessThanOrEqualTo(20000));
    });

    test('honors Retry-After header and JSON retry_after_seconds for HTTP 429 and 503', () async {
      final mockTransportClient = MockClient((http.Request request) async {
        return http.Response(
          jsonEncode(<String, Object?>{
            'status': 'error',
            'error_code': 'SERVICE_UNAVAILABLE',
            'message': 'Maintenance window',
          }),
          503,
          headers: <String, String>{
            'Retry-After': '45',
          },
        );
      });

      final alert = ApiAlert.initialize(
        baseUrl: 'https://alerts.example.com',
        appId: 'app_00000000',
        integrationKey: 'ak_test_example_demo_key',
        autoScheduleRetries: false,
        transportHttpClient: mockTransportClient,
      );

      final result = await alert.reportFailure(
        endpoint: '/api/v1/sync',
        method: 'POST',
        statusCode: 500,
        errorMessage: 'Sync failed',
      );

      expect(result.status, equals(ApiAlertDeliveryStatus.bufferedForRetry));
      expect(result.retryAfterSeconds, equals(45));
      alert.dispose();
    });
  });

  group('7. Permanent Non-Retryable Failure Handling', () {
    test('discards HTTP 400, 401, 403, 404, and 422 responses without buffering', () async {
      for (final permanentCode in <int>[400, 401, 403, 404, 422]) {
        final mockTransport = MockClient((http.Request request) async {
          return http.Response(
            jsonEncode(<String, String>{
              'status': 'error',
              'message': 'Permanent rejection $permanentCode',
            }),
            permanentCode,
          );
        });

        final alert = ApiAlert.initialize(
          baseUrl: 'https://alerts.example.com',
          appId: 'app_00000000',
          integrationKey: 'ak_test_example_demo_key',
          autoScheduleRetries: false,
          transportHttpClient: mockTransport,
        );

        final result = await alert.reportFailure(
          endpoint: '/api/v1/test',
          method: 'POST',
          statusCode: 500,
          errorMessage: 'Server error',
        );

        expect(result.isRetryable, isFalse);
        expect(alert.pendingRetryCount, equals(0));
        alert.dispose();
      }
    });
  });

  group('9, 10, 11 & 12. Concurrency, Recursion, Lifecycle & backend Schema Contract', () {
    test('handles concurrent reporting and simultaneous flush calls safely without duplicate deliveries', () async {
      var backendOnline = false;
      final deliveredEventIds = <String>[];

      final mockTransport = MockClient((http.Request request) async {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        if (!backendOnline) {
          return http.Response('{"status":"error"}', 503);
        }
        final decoded = jsonDecode(request.body) as Map<String, dynamic>;
        deliveredEventIds.add(decoded['event_id'] as String);
        return http.Response('{"status":"accepted"}', 201);
      });

      final alert = ApiAlert.initialize(
        baseUrl: 'https://alerts.example.com',
        appId: 'app_00000000',
        integrationKey: 'ak_test_example_demo_key',
        autoScheduleRetries: false,
        transportHttpClient: mockTransport,
      );

      // Fire 10 concurrent error reports while offline
      await Future.wait(
        List<Future<ApiAlertReportResult>>.generate(
          10,
          (int i) => alert.reportFailure(
            endpoint: '/api/v1/concurrent/$i',
            method: 'POST',
            statusCode: 500,
            errorMessage: 'Concurrent failure $i',
          ),
        ),
      );

      expect(alert.pendingRetryCount, equals(10));

      // Bring backend online and trigger 5 simultaneous flushPendingEvents() calls
      backendOnline = true;
      final flushResults = await Future.wait(
        List<Future<int>>.generate(
          5,
          (_) => alert.flushPendingEvents(),
        ),
      );

      final totalFlushed = flushResults.fold<int>(0, (int a, int b) => a + b);
      expect(totalFlushed, equals(10));
      expect(deliveredEventIds.toSet(), hasLength(10));
      expect(alert.pendingRetryCount, equals(0));

      alert.dispose();
    });

    test('prevents self-reporting recursion and respects runtime setEnabled(false) and dispose()', () async {
      var networkCalls = 0;
      final mockTransport = MockClient((http.Request request) async {
        networkCalls++;
        return http.Response('{"status":"accepted"}', 201);
      });

      final alert = ApiAlert.initialize(
        baseUrl: 'https://alerts.example.com',
        appId: 'app_00000000',
        integrationKey: 'ak_test_example_demo_key',
        transportHttpClient: mockTransport,
      );

      final selfReport = await alert.reportFailure(
        endpoint: 'https://alerts.example.com/api/v1/events/errors',
        method: 'POST',
        statusCode: 500,
        errorMessage: 'Recursive ingestion failure',
      );
      expect(
        selfReport.status,
        equals(ApiAlertDeliveryStatus.skippedSelfReport),
      );

      alert.setEnabled(false);
      final disabledReport = await alert.reportFailure(
        endpoint: '/api/v1/checkout',
        method: 'POST',
        statusCode: 500,
        errorMessage: 'Disabled failure',
      );
      expect(
        disabledReport.status,
        equals(ApiAlertDeliveryStatus.skippedDisabled),
      );
      expect(networkCalls, equals(0));

      alert.dispose();
      final disposedReport = await alert.reportFailure(
        endpoint: '/api/v1/checkout',
        method: 'POST',
        statusCode: 500,
        errorMessage: 'Disposed failure',
      );
      expect(
        disposedReport.status,
        equals(ApiAlertDeliveryStatus.skippedDisabled),
      );
    });
  });
}

class _CapturingErrorInterceptorHandler extends ErrorInterceptorHandler {
  DioException? forwardedError;

  @override
  void next(DioException err) {
    forwardedError = err;
  }
}

class _CapturingResponseInterceptorHandler extends ResponseInterceptorHandler {
  Response<dynamic>? forwardedResponse;

  @override
  void next(Response<dynamic> response) {
    forwardedResponse = response;
  }
}

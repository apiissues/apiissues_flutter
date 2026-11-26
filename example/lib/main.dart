import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:apiissues/apiissues.dart';
import 'package:dio/dio.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Complete, self-contained example demonstrating all Phase 4C.1 capabilities
/// using mock endpoints (never transmits events to a production server):
///
/// 1. Package initialization with persistent offline storage (`FileEventQueueStore`)
/// 2. Connecting an existing `Dio` client (`ApiAlertDioInterceptor`)
/// 3. Successful request (`HTTP 200` - ignored by monitoring)
/// 4. Client error (`HTTP 404` - ignored by default `5xx` + `429` policy)
/// 5. Server failure detection (`HTTP 500`)
/// 6. Rate-limit detection (`HTTP 429`)
/// 7. Network timeout detection (`DioExceptionType.connectionTimeout`)
/// 8. Persistent offline queue & automatic retry after simulated app restart
/// 9. Runtime enable / disable monitoring (`ApiAlert.instance.setEnabled(...)`)
/// 10. Manual event reporting (`ApiAlert.instance.reportFailure(...)`)
Future<void> main() async {
  final tempStorageDir =
      await Directory.systemTemp.createTemp('api_alert_example_');
  var backendOnline = true;
  final ingestedEvents = <Map<String, dynamic>>[];

  // Mock Express ingestion server (POST http://localhost:8000/api/v1/events/errors)
  final mockIngestionHttpClient = MockClient((http.Request request) async {
    if (!backendOnline) {
      throw const SocketException('Simulated device offline state');
    }

    final payload = jsonDecode(request.body) as Map<String, dynamic>;
    ingestedEvents.add(payload);

    return http.Response(
      jsonEncode(<String, Object?>{
        'status': 'accepted',
        'message': 'Error event recorded.',
        'app_id': payload['app_id'],
        'event_id': payload['event_id'],
        'received_at': DateTime.now().toUtc().toIso8601String(),
      }),
      201,
      headers: <String, String>{
        'content-type': 'application/json',
        'X-Api-Alert-Ignore': 'true',
      },
    );
  });

  print('=== 1. Initializing ApiAlert with Persistent Offline Storage ===');
  ApiAlert.initialize(
    baseUrl: 'http://localhost:8000',
    appId: 'app_00000000', // Example/demo App ID (not a real dashboard value)
    integrationKey: 'ak_test_example_demo_key',
    platform: ApiAlertPlatform.flutter,
    language: 'en',
    appVersion: '1.3.0',
    persistenceDirectoryPath: tempStorageDir.path,
    autoScheduleRetries: false, // Deterministic flushing for demo output
    endpointTemplates: <EndpointTemplateRule>[
      EndpointTemplateRule(
        pattern: RegExp(r'^/api/v1/merchants/[^/]+/terminals/[^/]+$'),
        replacement: '/api/v1/merchants/:merchantId/terminals/:terminalId',
      ),
    ],
    transportHttpClient: mockIngestionHttpClient,
    onDebugLog: (String message, {Object? error}) {
      print('  [SDK Debug] $message ${error ?? ''}');
    },
  );
  await ApiAlert.instance.ensureInitialized();

  // Connect an existing Dio client using a local mock HttpClientAdapter
  final dio = Dio(BaseOptions(baseUrl: 'https://mock-api.example.local'))
    ..httpClientAdapter = _MockAppBackendAdapter()
    ..interceptors.add(ApiAlertDioInterceptor());

  print('\n=== 2. Executing Successful Request (HTTP 200) ===');
  final okResponse = await dio.get<Map<String, dynamic>>('/api/v1/health');
  print('  Response status: ${okResponse.statusCode} | Reported events: ${ingestedEvents.length}');

  print('\n=== 3. Executing Client 404 Request (Ignored by Default Policy) ===');
  try {
    await dio.get<dynamic>('/api/v1/items/missing');
  } on DioException catch (e) {
    print('  Caught HTTP ${e.response?.statusCode} | Reported events: ${ingestedEvents.length}');
  }

  print('\n=== 4. Detecting HTTP 500 Server Error via Dio ===');
  try {
    await dio.post<dynamic>(
      '/api/v1/users/550e8400-e29b-41d4-a716-446655440000/scan?token=secret123',
    );
  } on DioException catch (e) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    print('  Caught HTTP ${e.response?.statusCode} | Sanitized endpoint reported: ${ingestedEvents.last['endpoint']}');
  }

  print('\n=== 5. Detecting HTTP 429 Rate Limit via Dio ===');
  try {
    await dio.get<dynamic>('/api/v1/merchants/m_99/terminals/t_42');
  } on DioException catch (e) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    print('  Caught HTTP ${e.response?.statusCode} | Templated endpoint reported: ${ingestedEvents.last['endpoint']}');
  }

  print('\n=== 6. Detecting Network Timeout via Dio ===');
  try {
    await dio.get<dynamic>('/api/v1/sync/timeout');
  } on DioException catch (e) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
    print('  Caught ${e.type.name} | Reported error_type: ${ingestedEvents.last['error_type']}');
  }

  print('\n=== 7. Persistent Offline Queue & Restart Recovery ===');
  backendOnline = false;
  final offlineResult = await ApiAlert.instance.reportFailure(
    endpoint: '/api/v1/offline/batch',
    method: 'POST',
    statusCode: 503,
    errorType: ApiErrorType.serviceUnavailable.code,
    errorMessage: 'Batch sync failed while offline',
    durationMs: 1200,
  );
  print(
    '  Offline report status: ${offlineResult.status.name} '
    '(eventId: ${offlineResult.eventId}, pending in queue: ${ApiAlert.instance.pendingRetryCount})',
  );

  // Simulate app termination and cold restart using the same persistenceDirectoryPath
  ApiAlert.instance.dispose();
  print('  Simulated app termination. Restarting SDK with backend back online...');

  backendOnline = true;
  ApiAlert.initialize(
    baseUrl: 'http://localhost:8000',
    appId: 'app_00000000',
    integrationKey: 'ak_test_example_demo_key',
    persistenceDirectoryPath: tempStorageDir.path,
    transportHttpClient: mockIngestionHttpClient,
  );
  await ApiAlert.instance.ensureInitialized();
  final flushed = await ApiAlert.instance.flushPendingEvents();
  print(
    '  Restored & flushed events after restart: $flushed '
    '(preserved eventId: ${ingestedEvents.last['event_id']})',
  );

  print('\n=== 8. Runtime Enable / Disable Monitoring ===');
  ApiAlert.instance.setEnabled(false);
  final disabledResult = await ApiAlert.instance.reportFailure(
    endpoint: '/api/v1/ignored/while/disabled',
    method: 'GET',
    statusCode: 500,
    errorMessage: 'Should not be sent while disabled',
  );
  print('  Report while disabled: ${disabledResult.status.name}');
  ApiAlert.instance.setEnabled(true);

  print('\n=== 9. Manual Event Reporting ===');
  final manualResult = await ApiAlert.instance.reportFailure(
    endpoint: '/api/v1/payments/settle',
    method: 'POST',
    statusCode: 502,
    errorType: ApiErrorType.badGateway.code,
    errorMessage: 'Upstream settlement gateway timeout for user jane@example.com',
    durationMs: 3120,
  );
  print(
    '  Manual report status: ${manualResult.status.name} | '
    'Sanitized message: "${ingestedEvents.last['error_message']}"',
  );

  ApiAlert.instance.dispose();
  await tempStorageDir.delete(recursive: true);
}

/// Local mock Dio adapter that simulates application API responses without
/// making any real external network calls.
class _MockAppBackendAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;

    if (path.contains('/timeout')) {
      throw DioException.connectionTimeout(
        timeout: const Duration(seconds: 3),
        requestOptions: options,
      );
    }

    if (path.contains('/health')) {
      return ResponseBody.fromString(
        '{"ok":true}',
        200,
        headers: <String, List<String>>{
          Headers.contentTypeHeader: <String>[Headers.jsonContentType],
        },
      );
    }

    if (path.contains('/missing')) {
      return ResponseBody.fromString(
        '{"error":"Item not found"}',
        404,
        statusMessage: 'Not Found',
        headers: <String, List<String>>{
          Headers.contentTypeHeader: <String>[Headers.jsonContentType],
        },
      );
    }

    if (path.contains('/merchants/')) {
      return ResponseBody.fromString(
        '{"error":"Rate limit exceeded"}',
        429,
        statusMessage: 'Too Many Requests',
        headers: <String, List<String>>{
          Headers.contentTypeHeader: <String>[Headers.jsonContentType],
        },
      );
    }

    return ResponseBody.fromString(
      '{"error":"Database connection pool exhausted for secret_token=abc"}',
      500,
      statusMessage: 'Internal Server Error',
      headers: <String, List<String>>{
        Headers.contentTypeHeader: <String>[Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

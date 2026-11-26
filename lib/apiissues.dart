/// Reusable Dart and Flutter monitoring SDK for the centralized apiissues.com.
///
/// Captures and reports HTTP, Dio, timeout, and network failures across
/// Flutter Android, iOS, and Web applications to the Express + MySQL 8.0+
/// backend (`POST /api/v1/events/errors`) with offline queue support,
/// exponential-backoff retry scheduling, and strict privacy sanitization.
library apiissues;

export 'src/client/api_alert_client.dart';
export 'src/config/api_alert_config.dart';
export 'src/integrations/api_alert_dio_interceptor.dart';
export 'src/integrations/api_alert_http_client.dart';
export 'src/models/api_alert_platform.dart';
export 'src/models/api_alert_response.dart';
export 'src/models/api_error_event.dart';
export 'src/models/api_error_type.dart';
export 'src/security/payload_sanitizer.dart';
export 'src/storage/event_queue_store.dart';
export 'src/storage/file_event_queue_store.dart';
export 'src/transport/api_alert_transport.dart';
export 'src/transport/retry_buffer.dart';
export 'src/transport/retry_scheduler.dart';
export 'src/utils/async_lock.dart';
export 'src/utils/detect_language.dart';
export 'src/utils/detect_platform.dart';
export 'src/utils/event_id_generator.dart';


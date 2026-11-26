import 'dart:js_interop';

import '../security/payload_sanitizer.dart';

@JS('navigator.language')
external String? get _navigatorLanguage;

// Reads the browser language (e.g. `en-US`, `ur`) without `dart:html`.
String detectDeviceLanguage() {
  try {
    final raw = _navigatorLanguage?.trim() ?? '';
    if (raw.isNotEmpty) {
      return raw;
    }
  } catch (_) {
    // Fall through to default.
  }
  return PayloadSanitizer.defaultLanguage;
}

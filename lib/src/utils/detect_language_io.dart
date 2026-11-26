import 'dart:io' show Platform;

import '../security/payload_sanitizer.dart';

// Reads the device locale via `dart:io` (e.g. `en_US`, `ur_PK`).
String detectDeviceLanguage() {
  try {
    final raw = Platform.localeName.trim();
    if (raw.isNotEmpty) {
      return raw;
    }
  } catch (_) {
    // Fall through to default.
  }
  return PayloadSanitizer.defaultLanguage;
}

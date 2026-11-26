import 'dart:io' show Platform;

import '../models/api_alert_platform.dart';

// Detects the current runtime platform using `dart:io`.
ApiAlertPlatform detectPlatform() {
  if (Platform.isAndroid) {
    return ApiAlertPlatform.android;
  }
  if (Platform.isIOS) {
    return ApiAlertPlatform.ios;
  }
  return ApiAlertPlatform.flutter;
}

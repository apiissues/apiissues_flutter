/// Supported client platforms recognized by the apiissues.com backend.
///
/// Maps directly to the backend validation rule:
/// `android | ios | flutter | web` (case-insensitive on ingest).
enum ApiAlertPlatform {
  /// Multi-platform Flutter runtime.
  flutter('flutter'),

  /// Android platform target.
  android('android'),

  /// iOS platform target.
  ios('ios'),

  /// Web platform target.
  web('web');

  const ApiAlertPlatform(this.wireValue);

  /// Lowercase wire string sent in the JSON telemetry payload (`platform`).
  final String wireValue;

  /// Parses a string into an [ApiAlertPlatform], defaulting to [flutter].
  static ApiAlertPlatform fromString(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return ApiAlertPlatform.flutter;
    }
    switch (raw.trim().toLowerCase()) {
      case 'android':
        return ApiAlertPlatform.android;
      case 'ios':
        return ApiAlertPlatform.ios;
      case 'web':
        return ApiAlertPlatform.web;
      case 'flutter':
      default:
        return ApiAlertPlatform.flutter;
    }
  }
}

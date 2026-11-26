import 'dart:math';

/// Generates cryptographically random, URL-safe `event_id` strings that comply
/// with the backend backend validation rule:
/// `['required', 'string', 'min:8', 'max:64', 'regex:/^[A-Za-z0-9_.:-]+$/']`.
class EventIdGenerator {
  EventIdGenerator._();

  static final RegExp _validEventIdRegex = RegExp(r'^[A-Za-z0-9_.:-]{8,64}$');
  static final Random _random = _createRandom();

  static Random _createRandom() {
    try {
      return Random.secure();
    } catch (_) {
      return Random();
    }
  }

  /// Generates a unique `event_id` formatted as `evt_<timestampHex>_<16HexChars>`.
  static String generate() {
    final nowMicros = DateTime.now().toUtc().microsecondsSinceEpoch;
    final timeHex = nowMicros.toRadixString(16);
    final buffer = StringBuffer('evt_')
      ..write(timeHex)
      ..write('_');

    for (var i = 0; i < 8; i++) {
      final byte = _random.nextInt(256);
      buffer.write(byte.toRadixString(16).padLeft(2, '0'));
    }

    return buffer.toString();
  }

  /// Validates whether [candidate] satisfies the backend `event_id` constraints.
  static bool isValidEventId(String candidate) {
    return _validEventIdRegex.hasMatch(candidate);
  }
}

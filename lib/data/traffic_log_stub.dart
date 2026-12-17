import 'package:flutter/foundation.dart';

class TrafficLog {
  static const fields = 6;
  static const keepDays = 30;
  static const maxKeysPerDay = 400;
  static const flushGap = Duration(seconds: 5);

  static String dayKey(DateTime at) =>
      '${at.year.toString().padLeft(4, '0')}-'
      '${at.month.toString().padLeft(2, '0')}-'
      '${at.day.toString().padLeft(2, '0')}';

  String? dirOverride;
  Duration flushEvery = const Duration(seconds: 5);

  Future<void> init() async {}

  void add({
    required String source,
    required String kind,
    required String trigger,
    required int bytes,
    bool metered = false,
  }) {}

  void hit({
    required String source,
    required String kind,
    String trigger = 'play',
  }) {}

  void waste({
    required String source,
    required String kind,
    required int bytes,
  }) {}

  void played({required String source, required int bytes}) {}

  Map<String, Map<String, List<int>>> snapshot() => const {};

  Future<void> flush() async {}

  Future<void> close() async {}

  @visibleForTesting
  void reset() {}
}

TrafficLog? trafficLogOverride;
TrafficLog _default = TrafficLog();
TrafficLog get trafficLog => trafficLogOverride ?? _default;

@visibleForTesting
void resetTrafficLog() {
  _default = TrafficLog();
}

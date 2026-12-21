import 'package:flutter_test/flutter_test.dart';
import 'package:vsl_school/services/download_service.dart';

bool _stalled({
  bool running = true,
  Duration away = const Duration(minutes: 2),
  int before = 120,
  int after = 120,
  bool online = true,
}) => backgroundStallSuspected(
  running: running,
  away: away,
  finishedBefore: before,
  finishedAfter: after,
  online: online,
);

void main() {
  group('backgroundStallSuspected', () {
    test('no progress while away and online: stalled', () {
      expect(_stalled(), isTrue);
      expect(_stalled(away: const Duration(seconds: 45)), isTrue);
    });

    test('a short trip to the background is not judged', () {
      expect(_stalled(away: const Duration(seconds: 44)), isFalse);
      expect(_stalled(away: Duration.zero), isFalse);
    });

    test('any finished file means it kept going', () {
      expect(_stalled(after: 121), isFalse);
      expect(_stalled(before: 0, after: 1), isFalse);
    });

    test('offline explains the stall: no hint', () {
      expect(_stalled(online: false), isFalse);
    });

    test('a batch that ended, was cancelled or is canceling: no hint', () {
      expect(_stalled(running: false), isFalse);
    });
  });
}

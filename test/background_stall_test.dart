import 'package:flutter_test/flutter_test.dart';
import 'package:vsl_school/services/download_service.dart';

bool _stalled({
  bool running = true,
  bool sameBatch = true,
  Duration away = const Duration(minutes: 3),
  int before = 120,
  int after = 120,
  int bytesBefore = 400000000,
  int bytesAfter = 400000000,
  bool online = true,
}) => backgroundStallSuspected(
  running: running,
  sameBatch: sameBatch,
  away: away,
  finishedBefore: before,
  finishedAfter: after,
  bytesBefore: bytesBefore,
  bytesAfter: bytesAfter,
  online: online,
);

void main() {
  group('backgroundStallSuspected', () {
    test('no progress while away and online: stalled', () {
      expect(_stalled(), isTrue);
      expect(_stalled(away: const Duration(seconds: 90)), isTrue);
    });

    test('a short trip to the background is not judged', () {
      // Lesson videos are large: a slow file may well take over a minute.
      expect(_stalled(away: const Duration(seconds: 89)), isFalse);
      expect(_stalled(away: const Duration(seconds: 45)), isFalse);
      expect(_stalled(away: Duration.zero), isFalse);
    });

    test('any finished file means it kept going', () {
      expect(_stalled(after: 121), isFalse);
      expect(_stalled(before: 0, after: 1), isFalse);
    });

    test('any fetched byte means it is slow, not blocked', () {
      expect(_stalled(bytesAfter: 400000001), isFalse);
      expect(_stalled(bytesBefore: 0, bytesAfter: 1), isFalse);
      // Bytes that did not move (or went back, e.g. a retried file) do not
      // count as progress.
      expect(_stalled(bytesAfter: 300000000), isTrue);
    });

    test('offline explains the stall: no hint', () {
      expect(_stalled(online: false), isFalse);
    });

    test('a batch that ended, was cancelled or is canceling: no hint', () {
      expect(_stalled(running: false), isFalse);
    });

    test('a new batch started after the paused one ended: no hint', () {
      // Its counts start over, so they say nothing about the old batch.
      expect(_stalled(sameBatch: false), isFalse);
      expect(_stalled(sameBatch: false, before: 300, after: 2), isFalse);
    });
  });
}

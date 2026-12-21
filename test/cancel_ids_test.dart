import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vsl_school/services/download_service.dart';

DownloadTask _t(String name, int attempt) => DownloadTask(
      taskId: '$name.mp4#$attempt',
      url: 'https://example.invalid/videos/$name.mp4',
      filename: '$name.mp4',
      group: 'vsl_downloads',
    );

void main() {
  group('nativeCancelIds', () {
    test('keeps an attempt started after the cancel began', () {
      // A was cancelled (attempt 1 released); a new batch then started A#2
      // and B#3 before the native list was read.
      final ids = nativeCancelIds(
        collected: ['A.mp4#1'],
        native: [_t('A', 1), _t('A', 2), _t('B', 3)],
        current: {'A': 'A.mp4#2', 'B': 'B.mp4#3'},
        tracked: {'A', 'B'},
      );
      expect(ids, ['A.mp4#1']);
    });

    test('sweeps leftovers, stale attempts and ungrouped current ones', () {
      final ids = nativeCancelIds(
        collected: const [],
        native: [
          _t('Old', 7), // previous run, never tracked
          _t('C', 4), // stale: C's current attempt is #5
          _t('C', 5), // live
          _t('D', 6), // current, but not part of any batch here
        ],
        current: {'C': 'C.mp4#5', 'D': 'D.mp4#6'},
        tracked: {'C'},
      );
      expect(ids.toSet(), {'Old.mp4#7', 'C.mp4#4', 'D.mp4#6'});
    });

    test('the late pass stops what registered after the cancel, nothing new',
        () {
      // The cancel's wait gave up while a flush was still registering A#1
      // and B#2, and the reschedule of killed tasks brought back Old#3 (not
      // claimed after the cancel). Meanwhile the user started A#10 and C#9.
      final ids = nativeCancelIds(
        collected: ['A.mp4#1', 'B.mp4#2'],
        native: [_t('A', 1), _t('B', 2), _t('Old', 3), _t('A', 10), _t('C', 9)],
        current: {'A': 'A.mp4#10', 'C': 'C.mp4#9'},
        tracked: {'A', 'C'},
      );
      expect(ids.toSet(), {'A.mp4#1', 'B.mp4#2', 'Old.mp4#3'});
    });

    test('collected ids are cancelled even when the native list is empty',
        () {
      final ids = nativeCancelIds(
        collected: ['A.mp4#1', 'B.mp4#2', 'A.mp4#1'],
        native: const [],
        current: const {},
        tracked: const {},
      );
      expect(ids.toSet(), {'A.mp4#1', 'B.mp4#2'});
      expect(ids.length, 2);
    });
  });
}

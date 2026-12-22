import 'package:flutter_test/flutter_test.dart';
import 'package:vsl_school/services/download_service.dart';
import 'package:vsl_school/services/update_service.dart';

VideoEntry _e(String name, int size, [String sha = '']) =>
    VideoEntry(name: name, size: size, sha256: sha);

void main() {
  group('UpdateService.differs', () {
    test('compares sha256 when both sides know it', () {
      expect(UpdateService.differs(_e('a', 10, 'x'), _e('a', 10, 'x')), isFalse);
      // Same size, new content.
      expect(UpdateService.differs(_e('a', 10, 'x'), _e('a', 10, 'y')), isTrue);
      // The hash wins over a size difference.
      expect(UpdateService.differs(_e('a', 11, 'x'), _e('a', 10, 'x')), isFalse);
    });

    test('falls back to size when either hash is unknown', () {
      expect(UpdateService.differs(_e('a', 10), _e('a', 10, 'x')), isFalse);
      expect(UpdateService.differs(_e('a', 10, 'x'), _e('a', 12)), isTrue);
      expect(UpdateService.differs(_e('a', 10), _e('a', 10)), isFalse);
    });
  });

  group('UpdateService.computeDiffs', () {
    test('groups changed and removed copies by lesson', () {
      final remote = {
        for (final e in [
          _e('TOANL1KB01_01', 100, 'aa'),
          _e('TOANL1KB01_02', 200, 'new'),
          _e('TVL2KB03_01', 300),
        ])
          e.name: e,
      };
      final downloaded = {
        for (final e in [
          _e('TOANL1KB01_01', 100, 'aa'), // unchanged
          _e('TOANL1KB01_02', 200, 'old'), // re-encoded, same size
          _e('TOANL1KB01_03', 50, 'zz'), // gone from the CDN
          _e('TVL2KB03_01', 299, 'qq'), // size differs, remote has no hash
          _e('Ending', 10), // no lesson
        ])
          e.name: e,
      };
      final diffs = UpdateService.computeDiffs(remote, downloaded);
      final byLesson = {for (final d in diffs) d.lesson: d};
      expect(byLesson.keys, unorderedEquals(['TOANL1KB01', 'TVL2KB03', '']));
      expect(byLesson['TOANL1KB01']!.changed.map((e) => e.name),
          ['TOANL1KB01_02']);
      expect(byLesson['TOANL1KB01']!.removed, ['TOANL1KB01_03']);
      expect(byLesson['TOANL1KB01']!.bytes, 200);
      expect(byLesson['TVL2KB03']!.changed.single.size, 300);
      expect(byLesson['']!.removed, ['Ending']);
    });

    test('is empty when everything matches', () {
      final e = _e('TOANL1KB01_01', 100, 'aa');
      expect(UpdateService.computeDiffs({e.name: e}, {e.name: e}), isEmpty);
      expect(UpdateService.computeDiffs({e.name: e}, const {}), isEmpty);
    });
  });

  test('files already on their way are not offered again', () {
    const a = VideoEntry(name: 'A_01', size: 1, sha256: '');
    const b = VideoEntry(name: 'A_02', size: 1, sha256: '');
    final left = UpdateService.withoutInFlight(const [
      LessonDiff('A', changed: [a, b]),
      LessonDiff('B', changed: [a]),
      LessonDiff('C', removed: ['C_01']),
    ], (n) => n == 'A_01');
    expect([for (final d in left) d.lesson], ['A', 'C']);
    expect(left.first.changed, [b]);
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:vsl_school/models/lesson.dart';

LessonSegment _row(String level, String content, String video) =>
    LessonSegment(content: content, level: level, video: video);

void main() {
  group('lessonIdOf', () {
    test('extracts the lesson id from video names', () {
      expect(lessonIdOf('TOANL1KB01_02'), 'TOANL1KB01');
      expect(lessonIdOf('TVL5KB12_10'), 'TVL5KB12');
      expect(lessonIdOf('TOANL3KB01'), 'TOANL3KB01');
    });

    test('returns null for anything else', () {
      expect(lessonIdOf('Ending'), isNull);
      expect(lessonIdOf('TOANL6KB01_01'), isNull); // grades are 1–5
      expect(lessonIdOf('xTOANL1KB01_01'), isNull); // anchored at the start
      expect(lessonIdOf(''), isNull);
    });
  });

  group('outlineRoles', () {
    test('indents the rows of a section until a top-level number', () {
      final rows = [
        _row('1', '1. Giới thiệu', 'A_01'),
        _row('1', '2. Nhiều hơn, ít hơn', 'A_02'),
        _row('0', '3. Lớn hơn, bé hơn', 'A_03'),
        _row('1', 'a. Dấu lớn hơn, bé hơn', 'A_03'),
        _row('1', 'b) Bằng nhau', 'A_04'),
        _row('1', '4. Củng cố - Dặn dò', 'A_05'),
      ];
      expect(outlineRoles(rows), [
        OutlineRole.item,
        OutlineRole.item,
        OutlineRole.section,
        OutlineRole.child,
        OutlineRole.child,
        OutlineRole.item,
      ]);
    });

    test('dotted sub-numbers stay in the section, a new header ends it', () {
      final rows = [
        _row('0', '2. So sánh các số', 'B_02'),
        _row('1', '2.1. Ví dụ 1', 'B_02'),
        _row('1', '2.2 Ví dụ 2', 'B_03'),
        _row('0', '3. Luyện tập', 'B_04'),
        _row('1', '3.1. Bài 1', 'B_04'),
      ];
      expect(outlineRoles(rows), [
        OutlineRole.section,
        OutlineRole.child,
        OutlineRole.child,
        OutlineRole.section,
        OutlineRole.child,
      ]);
    });

    test('an un-numbered header still collects its rows', () {
      final rows = [
        _row('0', 'Ôn tập', 'C_01'),
        _row('1', 'a. Bài 1', 'C_01'),
        _row('1', '2. Bài 2', 'C_02'),
      ];
      expect(outlineRoles(rows), [
        OutlineRole.section,
        OutlineRole.child,
        OutlineRole.item,
      ]);
    });
  });
}

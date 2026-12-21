import 'package:flutter_test/flutter_test.dart';
import 'package:vsl_school/utils/format.dart';

void main() {
  group('formatBytes', () {
    test('zero and negative read as 0 MB', () {
      expect(formatBytes(0), '0 MB');
      expect(formatBytes(-5), '0 MB');
    });

    test('rounds to whole megabytes below 1 GB', () {
      expect(formatBytes(1048576), '1 MB');
      expect(formatBytes(37 * 1048576 + 400000), '37 MB');
      expect(formatBytes(1023 * 1048576), '1023 MB');
    });

    test('switches to one-decimal gigabytes at 1024 MB', () {
      expect(formatBytes(1024 * 1048576), '1.0 GB');
      expect(formatBytes((2.7 * 1024 * 1048576).round()), '2.7 GB');
    });
  });

  group('stripBom', () {
    test('drops one leading BOM', () {
      expect(stripBom('\ufeff{"a":1}'), '{"a":1}');
      expect(stripBom('\ufeff\ufeffx'), '\ufeffx');
    });

    test('leaves other text alone', () {
      expect(stripBom(''), '');
      expect(stripBom('1\n00:00:00,000 --> 00:00:01,000'),
          '1\n00:00:00,000 --> 00:00:01,000');
      expect(stripBom('a\ufeff'), 'a\ufeff');
    });
  });
}

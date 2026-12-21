import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';
import 'package:vsl_school/services/caption_service.dart';
import 'package:vsl_school/widgets/lesson_video_player.dart'
    show captionFontSize;

const _vi = '''
1
00:00:00,000 --> 00:00:02,000
Xin chào

2
00:00:01,500 --> 00:00:03,000
các em

3
00:00:04,000 --> 00:00:05,000
Tạm biệt
''';

const _en = '''
1
00:00:00,000 --> 00:00:02,000
Hello

2
00:00:01,500 --> 00:00:03,000
everyone

3
00:00:04,000 --> 00:00:05,000
Goodbye
''';

Duration _ms(int ms) => Duration(milliseconds: ms);

void main() {
  group('PreferredCaptionFile', () {
    test('parses Vietnamese cues', () {
      final cues = PreferredCaptionFile(_vi, null).captions;
      expect(cues.map((c) => c.text), ['Xin chào', 'các em', 'Tạm biệt']);
      expect(cues[1].start, _ms(1500));
      expect(cues[1].end, _ms(3000));
    });

    test('prefers English when it has the same cues', () {
      final cues = PreferredCaptionFile(_vi, _en).captions;
      expect(cues.map((c) => c.text), ['Hello', 'everyone', 'Goodbye']);
      // Timing always comes from the Vietnamese file.
      expect(cues[2].start, _ms(4000));
    });

    test('falls back to Vietnamese when English is missing or out of sync',
        () {
      expect(PreferredCaptionFile(_vi, '').captions.first.text, 'Xin chào');
      expect(PreferredCaptionFile(_vi, '   ').captions.first.text,
          'Xin chào');
      const oneCue = '1\n00:00:00,000 --> 00:00:01,000\nHello\n';
      final cues = PreferredCaptionFile(_vi, oneCue).captions;
      expect(cues.length, 3);
      expect(cues.first.text, 'Xin chào');
    });

    test('uses English alone when there is no Vietnamese file', () {
      final cues = PreferredCaptionFile('', _en).captions;
      expect(cues.first.text, 'Hello');
    });

    test('never throws on garbage, and yields no cues', () {
      expect(PreferredCaptionFile('not an srt at all', null).captions,
          isEmpty);
      expect(PreferredCaptionFile('', null).captions, isEmpty);
    });
  });

  group('captionTextAt', () {
    final cues = PreferredCaptionFile(_vi, null).captions;

    test('shows the single cue covering the position', () {
      expect(captionTextAt(cues, _ms(500)), 'Xin chào');
      expect(captionTextAt(cues, _ms(4500)), 'Tạm biệt');
    });

    test('joins overlapping cues one per line, in start order', () {
      expect(captionTextAt(cues, _ms(1800)), 'Xin chào\ncác em');
    });

    test('is empty between and after cues', () {
      expect(captionTextAt(cues, _ms(3500)), '');
      expect(captionTextAt(cues, _ms(9000)), '');
      expect(captionTextAt(const [], _ms(0)), '');
    });

    test('cue bounds are inclusive', () {
      expect(captionTextAt(cues, _ms(2000)), 'Xin chào\ncác em');
      expect(captionTextAt(cues, _ms(3000)), 'các em');
    });

    test('skips empty cue texts', () {
      final withEmpty = [
        const Caption(
            number: 1, start: Duration.zero, end: Duration(seconds: 2), text: ''),
        const Caption(
            number: 2, start: Duration.zero, end: Duration(seconds: 2), text: 'x'),
      ];
      expect(captionTextAt(withEmpty, _ms(100)), 'x');
    });
  });

  group('captionFontSize', () {
    test('scales with width within its clamp', () {
      expect(captionFontSize(200), 13);
      expect(captionFontSize(400), closeTo(16.8, 0.01));
      expect(captionFontSize(2000), 22);
      expect(captionFontSize(double.infinity), 14);
    });
  });
}

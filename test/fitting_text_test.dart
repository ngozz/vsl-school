import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vsl_school/widgets/fitting_text.dart';

Future<double> _sizeFor(WidgetTester tester, String text, double width,
    {int maxLines = 2}) async {
  await tester.pumpWidget(MaterialApp(
    home: Center(
      child: SizedBox(
        width: width,
        child: FittingText(text,
            maxLines: maxLines, minFontSize: 12, maxFontSize: 16),
      ),
    ),
  ));
  final rendered = tester.widget<Text>(find.byType(Text));
  return rendered.style!.fontSize!;
}

void main() {
  testWidgets('short text keeps the maximum size', (tester) async {
    expect(await _sizeFor(tester, 'Toán', 300), 16);
  });

  testWidgets('text that never fits gets the minimum size', (tester) async {
    expect(await _sizeFor(tester, 'word ' * 200, 120), 12);
  });

  testWidgets('in between, the result fits and snaps to half points',
      (tester) async {
    // The test font is square: each glyph is fontSize wide. 24 glyphs in
    // two 160 px lines fit at 12 but not at 16.
    const text = 'abcdefghijk abcdefghijk';
    final size = await _sizeFor(tester, text, 160);
    expect(size, greaterThan(12));
    expect(size, lessThan(16));
    expect(size * 2, (size * 2).roundToDouble());
    final painter = TextPainter(
      text: TextSpan(text: text, style: TextStyle(fontSize: size)),
      maxLines: 2,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: 160);
    expect(painter.didExceedMaxLines, isFalse);
    painter.dispose();
  });
}

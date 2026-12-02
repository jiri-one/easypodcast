import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/theme.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test_support.dart';

void main() {
  late String font;
  setUpAll(() async => font = await loadTestFonts());

  const style = TextStyle(fontSize: 20, height: 1.2, color: Colors.white);
  const scale = 1.5;

  Future<RenderParagraph> pump(
    WidgetTester tester,
    Widget text, {
    double width = 600,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: einkTheme(fontFamily: font),
        home: Material(
          child: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(scale)),
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(width: width, child: text),
            ),
          ),
        ),
      ),
    );
    return tester.renderObject<RenderParagraph>(find.byType(RichText));
  }

  Rect line(RenderParagraph paragraph, int start, int end) {
    final box = paragraph
        .getBoxesForSelection(
          TextSelection(baseOffset: start, extentOffset: end),
        )
        .single;
    return Rect.fromLTRB(
      box.left,
      box.bottom - style.fontSize! * scale / 16,
      box.right,
      box.bottom,
    );
  }

  testWidgets('only the marked span is underlined, below the letters', (
    tester,
  ) async {
    final paragraph = await pump(
      tester,
      const UnderlinedText.rich(
        TextSpan(
          children: [
            TextSpan(text: 'See '),
            UnderlinedSpan(text: 'gyp.example/jog'),
            TextSpan(text: ' now.'),
          ],
        ),
        style: style,
      ),
    );
    final expected = line(paragraph, 4, 19);
    final underlined = find.byType(UnderlinedText);
    expect(underlined, paints..rect(rect: expected, color: Colors.white));
    expect(underlined, paintsExactlyCountTimes(#drawRect, 1));
    final baseline = paragraph.getDryBaseline(
      paragraph.constraints,
      TextBaseline.alphabetic,
    )!;
    expect(expected.top, greaterThan(baseline + style.fontSize! * scale / 8));
  });

  testWidgets('a wrapped underline leaves the space at each break bare', (
    tester,
  ) async {
    final paragraph = await pump(
      tester,
      UnderlinedText('gyp quay jog', style: style),
      width: 80,
    );
    expect(
      find.byType(UnderlinedText),
      paints
        ..rect(rect: line(paragraph, 0, 3))
        ..rect(rect: line(paragraph, 4, 8))
        ..rect(rect: line(paragraph, 9, 12)),
    );
    expect(find.byType(UnderlinedText), paintsExactlyCountTimes(#drawRect, 3));
  });

  testWidgets('a cut title is underlined through its ellipsis', (tester) async {
    const text = 'gyp quay jog';
    for (final width in [95.0, 110.0]) {
      final paragraph = await pump(
        tester,
        UnderlinedText(
          text,
          style: style,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        width: width,
      );
      final visible = paragraph
          .getBoxesForSelection(
            const TextSelection(baseOffset: 0, extentOffset: text.length),
          )
          .single;
      final gyp = line(paragraph, 0, 3);
      expect(visible.right, greaterThan(gyp.right + style.fontSize!));
      expect(
        find.byType(UnderlinedText),
        paints..rect(
          rect: Rect.fromLTRB(gyp.left, gyp.top, visible.right, gyp.bottom),
        ),
      );
    }
  });
}

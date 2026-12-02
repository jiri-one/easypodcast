import 'dart:math' as math;
import 'dart:ui' show BoxHeightStyle;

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

  Rect under(Rect box, [double? bottom]) {
    bottom ??= box.bottom;
    return Rect.fromLTRB(
      box.left,
      bottom - style.fontSize! * scale / 16,
      box.right,
      bottom,
    );
  }

  List<Rect> boxes(
    RenderParagraph paragraph,
    int start,
    int end, [
    BoxHeightStyle height = BoxHeightStyle.tight,
  ]) => [
    for (final box in paragraph.getBoxesForSelection(
      TextSelection(baseOffset: start, extentOffset: end),
      boxHeightStyle: height,
    ))
      box.toRect(),
  ];

  Rect line(RenderParagraph paragraph, int start, int end) {
    final tight = boxes(
      paragraph,
      start,
      end,
    ).reduce((a, b) => a.expandToInclude(b));
    final max = boxes(
      paragraph,
      start,
      end,
      BoxHeightStyle.max,
    ).reduce((a, b) => a.expandToInclude(b));
    return under(tight, math.min(tight.bottom, max.bottom));
  }

  testWidgets('only the marked span is underlined, below the letters', (
    tester,
  ) async {
    const origin = Offset(12, 8);
    final paragraph = await pump(
      tester,
      Padding(
        padding: const EdgeInsets.only(left: 12, top: 8),
        child: UnderlinedText.rich(
          const TextSpan(
            children: [
              TextSpan(text: 'See '),
              UnderlinedSpan(text: 'gyp.example/jog'),
              TextSpan(text: ' now.'),
            ],
          ),
          style: style,
        ),
      ),
    );
    final expected = line(paragraph, 4, 19);
    final padded = find.byType(Padding);
    expect(
      padded,
      paints..rect(rect: expected.shift(origin), color: Colors.white),
    );
    expect(padded, paintsExactlyCountTimes(#drawRect, 1));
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
    final underlined = find.byType(UnderlinedText);
    expect(
      underlined,
      paints
        ..rect(rect: line(paragraph, 0, 3))
        ..rect(rect: line(paragraph, 4, 8))
        ..rect(rect: line(paragraph, 9, 12)),
    );
    expect(underlined, paintsExactlyCountTimes(#drawRect, 3));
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
      final visible = line(paragraph, 0, text.length);
      expect(
        visible.right,
        greaterThan(line(paragraph, 0, 3).right + style.fontSize!),
      );
      expect(find.byType(UnderlinedText), paints..rect(rect: visible));
    }
    await pump(
      tester,
      UnderlinedText(
        text,
        style: style,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      width: 80,
    );
    expect(find.byType(UnderlinedText), paintsExactlyCountTimes(#drawRect, 2));
  });

  testWidgets('a glyph from a fallback font keeps one straight line', (
    tester,
  ) async {
    const text = 'gyp \u{e5ca} jog';
    final paragraph = await pump(
      tester,
      UnderlinedText(
        text,
        style: style.copyWith(fontFamilyFallback: ['MaterialIcons']),
      ),
    );
    final underlined = find.byType(UnderlinedText);
    expect(underlined, paints..rect(rect: line(paragraph, 0, text.length)));
    expect(underlined, paintsExactlyCountTimes(#drawRect, 1));
  });

  testWidgets('a font taller than its line keeps each underline inside it', (
    tester,
  ) async {
    // Stands in for a fallback font far taller than the line, such as Tibetan.
    final paragraph = await pump(
      tester,
      UnderlinedText('gyp quay jog', style: style.copyWith(height: 0.5)),
      width: 80,
    );
    final underlined = find.byType(UnderlinedText);
    expect(
      underlined,
      paints
        ..paragraph()
        ..rect(rect: line(paragraph, 0, 3))
        ..rect(rect: line(paragraph, 4, 8))
        ..rect(rect: line(paragraph, 9, 12)),
    );
    expect(underlined, paintsExactlyCountTimes(#drawRect, 3));
  });

  testWidgets('a link split by bidi text leaves the words between bare', (
    tester,
  ) async {
    const url = 'https://example.org/\u05e9\u05dc\u05d5\u05dd';
    final paragraph = await pump(
      tester,
      UnderlinedText.rich(
        const TextSpan(
          children: [
            TextSpan(text: 'See '),
            UnderlinedSpan(text: url),
            TextSpan(text: ' \u05e2\u05d5\u05dc\u05dd'),
          ],
        ),
        style: style,
      ),
    );
    final pieces = boxes(paragraph, 4, 4 + url.length);
    final max = boxes(paragraph, 4, 4 + url.length, BoxHeightStyle.max);
    expect(pieces, hasLength(2));
    final underlined = find.byType(UnderlinedText);
    expect(
      underlined,
      paints
        ..rect(
          rect: under(
            pieces.first,
            math.min(pieces.first.bottom, max.first.bottom),
          ),
        )
        ..rect(
          rect: under(
            pieces.last,
            math.min(pieces.last.bottom, max.last.bottom),
          ),
        ),
    );
    expect(underlined, paintsExactlyCountTimes(#drawRect, 2));
  });

  testWidgets('the underline stays inside the text when spaces hang past it', (
    tester,
  ) async {
    final paragraph = await pump(
      tester,
      UnderlinedText(
        'gyp quay${' ' * 30}\njog',
        style: style,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      width: 200,
    );
    final underlined = find.byType(UnderlinedText);
    expect(
      underlined,
      paints..everything(
        (method, arguments) =>
            method != #drawRect ||
            (arguments.first as Rect).right <= paragraph.size.width,
      ),
    );
    expect(underlined, paintsExactlyCountTimes(#drawRect, 1));
  });
}

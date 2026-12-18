import 'dart:async';
import 'dart:ui' show SemanticsAction;

import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/l10n/app_localizations.dart';
import 'package:easypodcast/ui/cover_image.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/episode_page.dart';
import 'package:easypodcast/ui/episode_text.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/playback_position.dart';
import 'package:easypodcast/ui/player_views.dart';
import 'package:easypodcast/ui/theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart' show RendererBinding;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'fixtures/demo_library.dart';
import 'fixtures/demo_sync.dart';
import 'ui_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String font;
  setUpAll(() async => font = await loadTestFonts());

  testWidgets(
    'dragging previews a seek and releases it once, while a tap does nothing',
    (tester) async {
      final library = _PositionLibrary();
      final app = await UiHarness.open(tester, library: library);
      final player = app.services.player;
      final clock = find.byKey(PlaybackTimeline.positionKey);
      try {
        await _start(app);
        await player.pause();
        await tester.pumpAndSettle();
        library.positions.clear();

        final track = find.byKey(PlaybackTimeline.trackKey);
        final area = tester.getRect(track);
        final original = player.position.value;
        final shown = positionText(original, padMinutes: true);
        expect(tester.widget<Text>(clock).data, shown);
        await tester.tapAt(area.centerLeft + const Offset(24, 0));
        await tester.pumpAndSettle();
        expect(player.position.value, original);
        expect(library.positions, isEmpty);

        final cancelled = await tester.startGesture(area.center);
        await cancelled.moveTo(area.centerLeft);
        await tester.pump();
        expect(tester.widget<Text>(clock).data, isNot(shown));
        await cancelled.cancel();
        await tester.pumpAndSettle();
        expect(tester.widget<Text>(clock).data, shown);
        expect(library.positions, isEmpty);

        final drag = await tester.startGesture(area.center);
        await drag.moveTo(
          Offset(area.left + area.width * 0.30, area.center.dy),
        );
        await tester.pump();
        final first = tester.widget<Text>(clock).data;
        expect(first, isNot(shown));
        await drag.moveTo(
          Offset(area.left + area.width * 0.22, area.center.dy),
        );
        await tester.pump();
        final second = tester.widget<Text>(clock).data;
        expect(second, isNot(first));
        expect(library.positions, isEmpty);
        expect(player.position.value, original);

        await drag.up();
        await tester.pumpAndSettle();
        expect(library.positions, [player.position.value]);
        expect(positionText(player.position.value, padMinutes: true), second);
        expect(tester.widget<Text>(clock).data, second);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('the mini player redraws every ten seconds', (tester) async {
    final app = await UiHarness.open(tester, size: const Size(392, 785));
    double progress() => tester
        .widget<FractionallySizedBox>(
          find.byKey(const ValueKey('mini-progress')),
        )
        .widthFactor!;
    try {
      final initial = progress();
      expect(initial, closeTo(32 / 55, 0.0001));
      await app.mini(app.strings.play);
      await tester.pump(const Duration(seconds: 9));
      expect(progress(), initial);
      await tester.pump(const Duration(seconds: 2));
      expect(progress(), greaterThan(initial));
    } finally {
      await app.finish();
    }
  });

  testWidgets('the phone player keeps its cover and opens the next episode', (
    tester,
  ) async {
    final app = await UiHarness.open(
      tester,
      size: const Size(392, 785),
      playerCover: true,
    );
    try {
      await _start(app);
      final podcast = app.services.library.podcast(1)!;
      expect(find.widgetWithText(EinkHeader, podcast.title), findsOneWidget);
      expect(find.text(podcast.title), findsOneWidget);
      final cover = tester.getSize(find.byType(ColorFiltered));
      expect(cover.width, cover.height);
      expect(cover.width, greaterThan(100));

      final next = app.services.library.queue.first;
      final nextText = app.strings.nextInQueue(next.title);
      expect(find.widgetWithText(UnderlinedText, nextText), findsOne);
      await app.tapText(nextText);
      expect(find.widgetWithText(EpisodePage, next.title), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  testWidgets('the PC detail keeps its cover beside the title, scaled with '
      'the text', (tester) async {
    final app = await UiHarness.open(
      tester,
      size: dasungSize,
      desktopFont: font,
      playerCover: true,
    );
    try {
      await app.openEpisode(101);
      final page = find.byType(EpisodePage);
      final art = find.descendant(of: page, matching: find.byType(CoverArt));
      final title = find.descendant(
        of: page,
        matching: find.text(app.episode(101)),
      );
      // The 18 pt desktop font scales text by 24/14.
      expect(tester.getSize(art).width, moreOrLessEquals(96 * 24 / 14));
      expect(tester.getTopRight(art).dx, lessThan(tester.getTopLeft(title).dx));
      expect(
        tester.getTopLeft(title).dy,
        lessThan(tester.getBottomLeft(art).dy),
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets('the narrow PC window shows the cover above the title within '
      'half its height', (tester) async {
    final app = await UiHarness.open(
      tester,
      size: paperlikeSize,
      desktopFont: font,
      playerCover: true,
    );
    try {
      await app.openEpisode(101);
      final page = find.byType(EpisodePage);
      final art = find.descendant(of: page, matching: find.byType(RawImage));
      final title = find.descendant(
        of: page,
        matching: find.text(app.episode(101)),
      );
      expect(tester.getSize(art), const Size.square(793 / 2));
      expect(
        tester.getBottomLeft(art).dy,
        lessThan(tester.getTopLeft(title).dy),
      );
    } finally {
      await app.finish();
    }
  });

  for (final (window, size, room) in const [
    ('wide', dasungSize, (1204, 820)),
    ('narrow', paperlikeSize, (803, 745)),
  ]) {
    testWidgets('a click enlarges the $window PC cover to its own pixels; the '
        'second click of a double click leaves it and Esc closes it', (
      tester,
    ) async {
      final app = await UiHarness.open(
        tester,
        size: size,
        desktopFont: font,
        playerCover: true,
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      try {
        await app.openEpisode(101);
        final cover = find.descendant(
          of: find.byType(EpisodePage),
          matching: find.byType(CoverArt),
        );
        expect(find.bySemanticsLabel(app.strings.enlargeCover), findsOne);
        await mouse.moveTo(tester.getCenter(cover));
        await tester.pump();
        expect(_cursor(), SystemMouseCursors.zoomIn);

        await tester.tap(cover);
        await tester.pump();
        final image = find.descendant(
          of: enlargedCover,
          matching: find.byType(Image),
        );
        // The test cover has 576 pixels; the window has room for more.
        expect(
          tester.widget<Image>(image).image,
          isA<ResizeImage>().having(
            (image) => (image.width, image.height),
            'decoded at most',
            room,
          ),
        );
        expect(tester.getSize(image), const Size.square(576));
        expect(tester.getCenter(image), size.center(Offset.zero));
        expect(tester.widget<Image>(image).filterQuality, FilterQuality.none);
        final surface = find
            .ancestor(of: enlargedCover, matching: find.byType(ColoredBox))
            .first;
        expect(
          tester.widget<ColoredBox>(surface),
          isA<ColoredBox>()
              .having((box) => box.color, 'color', Colors.white)
              .having((box) => box.isAntiAlias, 'smoothed edge', isFalse),
        );
        expect(tester.getSize(surface), size);
        expect(
          find.descendant(
            of: enlargedCover,
            matching: find.byType(DecoratedBox),
          ),
          findsOne,
        );
        expect(_cursor(), SystemMouseCursors.zoomOut);
        expect(find.bySemanticsLabel(app.strings.close), findsOne);
        await tester.pump(doubleTapGuard - const Duration(milliseconds: 1));
        await tester.tapAt(tester.getCenter(cover));
        await tester.pump();
        expect(enlargedCover, findsOne);
        await app.press(LogicalKeyboardKey.escape);
        expect(enlargedCover, findsNothing);
        expect(cover, findsOne);
      } finally {
        await mouse.removePointer();
        await app.finish();
      }
    });
  }

  testWidgets('a PC click enlarges the cover shown, and a later double click '
      'closes it for good and frees its large image even before it shows; a '
      'cover not shown or smaller than its box is not enlarged', (
    tester,
  ) async {
    // As on the listener's monitors.
    tester.view.physicalSize = const Size(1600, 1200);
    tester.view.devicePixelRatio = 2;
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    addTearDown(() {
      tester.view.reset();
      debugDefaultTargetPlatformOverride = null;
    });
    const room = Size(752, 552);
    const cover = CoverImage('https://podcast.example/enlarged.png', scale: 2);
    const slow = CoverImage('https://podcast.example/slow.png', scale: 2);
    const broken = CoverImage('https://podcast.example/broken.png', scale: 2);
    const small = CoverImage('https://podcast.example/small.png', scale: 2);
    final slowFrame = Completer<ImageInfo>();
    final failure = Completer<ImageInfo>();
    Future<void> cacheHeading(CoverImage cover, Future<ImageInfo> frame) =>
        cacheThumbnail(cover, side: 96, pixelRatio: 2, frame: frame);
    // Only its width reaches the box.
    await cacheHeading(
      cover,
      Future.value(ImageInfo(image: blackImage(192, 108))),
    );
    await cacheEnlarged(cover, room, pixelRatio: 2);
    // Only its height reaches the box.
    await cacheHeading(
      slow,
      Future.value(ImageInfo(image: blackImage(108, 192))),
    );
    await cacheEnlarged(slow, room, pixelRatio: 2, frame: slowFrame.future);
    await cacheHeading(broken, failure.future);
    await cacheEnlarged(broken, room, pixelRatio: 2);
    await cacheHeading(small, Future.value(ImageInfo(image: blackImage(191))));
    final strings = lookupAppLocalizations(const Locale('en'));
    final cache = PaintingBinding.instance.imageCache;
    Future<ImageCacheStatus> status(ResizeImage image) async =>
        cache.statusForKey(await image.obtainKey(ImageConfiguration.empty));
    Future<void> show(List<CoverImage> covers) => tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Material(
          child: CoverHeading(
            urls: [for (final cover in covers) cover.url],
            child: const SizedBox(),
          ),
        ),
      ),
    );
    late Offset spot;
    Future<void> enlarge() async {
      spot = tester.getCenter(find.byType(CoverArt));
      await tester.tapAt(spot);
      await tester.pump();
      expect(enlargedCover, findsOne);
    }

    // Both clicks of a double click land where the cover was.
    Future<void> close() async {
      await tester.pump(doubleTapGuard);
      await tester.tapAt(spot);
      await tester.pump(doubleTapGuard - const Duration(milliseconds: 1));
      await tester.tapAt(spot);
      await tester.pump();
      expect(enlargedCover, findsNothing);
      await tester.pump(doubleTapGuard);
    }

    await show([cover]);
    await enlarge();
    await close();
    expect((await status(cover.enlarged(room, 2))).untracked, isTrue);
    expect((await status(cover.resized(96, 2))).keepAlive, isTrue);

    await show([slow]);
    await enlarge();
    expect(
      find.descendant(of: enlargedCover, matching: find.byType(DecoratedBox)),
      findsNothing,
    );
    await close();
    slowFrame.complete(ImageInfo(image: blackImage(192)));
    await tester.pump();
    expect((await status(slow.enlarged(room, 2))).untracked, isTrue);

    await show([broken, cover]);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(find.byType(CoverArt)));
    addTearDown(mouse.removePointer);
    Future<void> expectNoZoom() async {
      await tester.pump();
      expect(find.bySemanticsLabel(strings.enlargeCover), findsNothing);
      expect(_cursor(), isNot(SystemMouseCursors.zoomIn));
      await tester.tap(find.byType(CoverArt), warnIfMissed: false);
      await tester.pump();
      expect(enlargedCover, findsNothing);
    }

    await expectNoZoom();
    failure.completeError(const FormatException('Cover image unavailable'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(strings.enlargeCover), findsOne);
    await enlarge();
    expect(tester.widget<CoverArt>(enlargedCover).urls, [cover.url]);
    await close();

    await show([broken]);
    await expectNoZoom();

    await show([small]);
    await tester.pump();
    expect(tester.widget<RawImage>(find.byType(RawImage)).image?.width, 191);
    await expectNoZoom();
  });

  testWidgets('a phone cover is not enlarged', (tester) async {
    final app = await UiHarness.open(
      tester,
      size: const Size(392, 785),
      playerCover: true,
    );
    final cover = find.byType(CoverArt);
    try {
      await app.openEpisode(101);
      await tester.tap(cover);
      await tester.pump();
      expect(cover, findsOne);
      expect(find.bySemanticsLabel(app.strings.enlargeCover), findsNothing);
    } finally {
      await app.finish();
    }
  });

  testWidgets('an enlarged cover on a denser screen shows a small image at its '
      'own pixels', (tester) async {
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    const cover = CoverImage('https://podcast.example/small.png', scale: 2);
    await cacheEnlarged(
      cover,
      const Size(400, 300),
      pixelRatio: 2,
      frame: Future.value(ImageInfo(image: blackImage(192), scale: 2)),
    );
    await tester.pumpWidget(
      Center(
        child: SizedBox(
          width: 400,
          height: 300,
          child: Center(child: CoverArt.whole(urls: [cover.url])),
        ),
      ),
    );
    await tester.pump();
    expect(tester.getSize(find.byType(RawImage)), const Size.square(96));
  });

  testWidgets('Settings show and hide the phone speed and sleep controls', (
    tester,
  ) async {
    final app = await UiHarness.open(tester, size: const Size(392, 785));
    final l = app.strings;
    final speed = find.text(l.speed);
    final sleep = find.text(l.sleep);
    final speedRow = find.widgetWithText(EinkRow, l.speed);
    try {
      await app.mini(app.episode(101));
      expect(speed, findsNothing);
      expect(sleep, findsNothing);
      for (final (label, icon) in [
        (l.skipBackValue(15), Icons.fast_rewind),
        (l.skipForwardValue(30), Icons.fast_forward),
      ]) {
        expect(
          find.descendant(
            of: find.widgetWithText(TextButton, label),
            matching: find.byIcon(icon),
          ),
          findsOneWidget,
        );
      }
      await app.back();

      await app.section(LibrarySection.settings);
      expect(speedRow, findsNothing);
      await app.row(l.showSpeedAndSleep);
      expect(speedRow, findsOneWidget);
      await app.back();

      await app.mini(app.episode(101));
      expect(speed, findsOneWidget);
      expect(sleep, findsOneWidget);
      await app.tap(speed);
      await app.dialog(speedText(l, 1.2));
      await app.tap(sleep);
      await app.dialog(l.sleepEndOfEpisode);
      await app.back();

      await app.section(LibrarySection.settings);
      await app.row(l.showSpeedAndSleep);
      expect(speedRow, findsNothing);
      await app.back();
      await _start(app);
      expect(speed, findsNothing);
      expect(sleep, findsNothing);
      expect(app.services.settings.speed, 1.2);
      expect(app.services.player.speed, 1.2);
      expect(app.services.player.sleepAtEndOfEpisode, isFalse);
    } finally {
      await app.finish();
    }
  });

  testWidgets('the phone play button stays put while the position is checked', (
    tester,
  ) async {
    final app = await UiHarness.open(
      tester,
      size: const Size(392, 785),
      playerCover: true,
    );
    final check = Completer<void>();
    (app.services.sync as DemoSyncService).beforePlay = (_) => check.future;
    final button = find.descendant(
      of: find.byType(PlayerPage),
      matching: find.byType(FilledButton),
    );
    try {
      await app.mini(app.episode(101));
      final original = tester.getRect(button);
      await app.tap(button);
      final label = find.text(app.strings.checkingPosition).hitTestable();
      expect(label, findsNothing);
      await tester.pump(const Duration(seconds: 1));
      expect(label, findsOneWidget);
      expect(tester.getRect(button), original);
    } finally {
      check.complete();
      await app.finish();
    }
  });

  for (final width in [dasungSize.width, 1600.0]) {
    testWidgets('the PC player shows speed only when enabled at ${width}px', (
      tester,
    ) async {
      final app = await UiHarness.open(
        tester,
        size: Size(width, dasungSize.height),
        desktopFont: font,
      );
      final l = app.strings;
      final speed = find.descendant(
        of: find.byType(DesktopPlayer),
        matching: find.text(l.desktopSpeed(speedText(l, 1.0))),
      );
      try {
        expect(speed, findsNothing);
        await app.section(LibrarySection.settings);
        await app.row(l.showSpeedAndSleep);
        expect(speed, findsOneWidget);
        expect(find.text(l.sleep), findsNothing);
      } finally {
        await app.finish();
      }
    });
  }

  testWidgets('the PC player bar spans the window and refreshes each second', (
    tester,
  ) async {
    final app = await UiHarness.open(
      tester,
      size: dasungSize,
      desktopFont: font,
      playerCover: true,
    );
    final player = find.byType(DesktopPlayer);
    try {
      await app.tap(
        find.descendant(of: player, matching: find.text(app.strings.play)),
      );
      expect(
        tester.getSize(
          find.descendant(of: player, matching: find.byType(ColorFiltered)),
        ),
        const Size.square(72),
      );
      expect(
        tester.getSize(find.byKey(PlaybackTimeline.trackKey)).width,
        greaterThan(1000),
      );
      expect(find.text('32:00'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('32:01'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'a cold timeline and skip button explain when seeking is unavailable',
    (tester) async {
      final app = await UiHarness.open(tester, size: const Size(392, 785));
      final l = app.strings;
      final player = app.services.player;
      try {
        await app.mini(app.episode(101));
        await tester.pump(doubleTapGuard);
        final track = tester.getRect(find.byKey(PlaybackTimeline.trackKey));
        final drag = await tester.startGesture(track.center);
        await drag.moveBy(const Offset(70, 0));
        await drag.up();
        await tester.pumpAndSettle();
        expect(find.text(l.seekUnavailable), findsOneWidget);
        expect(
          find.widgetWithText(EinkError, l.seekUnavailable),
          findsOneWidget,
        );
        expect(player.current, isNull);
        expect(app.services.library.stateOf(101).positionMs, 32 * 60 * 1000);

        await app.tap(find.byIcon(Icons.play_arrow));
        expect(find.text(l.seekUnavailable), findsNothing);
        await player.stop();
        await tester.pumpAndSettle();
        await app.tapText(l.skipBackValue(15));
        expect(find.text(l.seekUnavailable), findsOneWidget);
        final title = find.descendant(
          of: find.byType(PlayerPage),
          matching: find.widgetWithText(UnderlinedText, app.episode(101)),
        );
        expect(
          tester
              .getRect(find.text(l.seekUnavailable))
              .overlaps(tester.getRect(title)),
          isTrue,
        );
        await app.tap(title);
        expect(
          find.widgetWithText(EpisodePage, app.episode(101)),
          findsOneWidget,
        );
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('a drag that ends while buffering applies its seek', (
    tester,
  ) async {
    final app = await UiHarness.open(tester, size: const Size(392, 785));
    final position = find.byKey(PlaybackTimeline.positionKey);
    final release = Completer<void>();
    try {
      await _start(app);
      await tester.pump(doubleTapGuard);
      app.engine.beforeSeek = (_) => release.future;
      final original = tester.widget<Text>(position).data;
      final track = tester.getRect(find.byKey(PlaybackTimeline.trackKey));
      final drag = await tester.startGesture(track.center);
      await drag.moveBy(const Offset(70, 0));
      await tester.pump();
      final preview = tester.widget<Text>(position).data;
      expect(preview, isNot(original));
      app.engine.buffer();
      await tester.pump();
      await drag.up();
      await tester.pump();
      expect(find.text(app.strings.seekUnavailable), findsNothing);
      expect(tester.widget<Text>(position).data, preview);

      final expected =
          app.services.player.position.value - const Duration(seconds: 15);
      await tester.tap(
        find.widgetWithText(TextButton, app.strings.skipBackValue(15)),
      );
      await tester.pump();
      expect(
        tester.widget<Text>(position).data,
        positionText(expected, padMinutes: true),
      );

      release.complete();
      await tester.pumpAndSettle();
      expect(app.engine.position, expected);
    } finally {
      if (!release.isCompleted) release.complete();
      await app.finish();
    }
  });

  testWidgets('a released drag keeps its target while the seek waits', (
    tester,
  ) async {
    final app = await UiHarness.open(tester, size: const Size(392, 785));
    final position = find.byKey(PlaybackTimeline.positionKey);
    final hold = Completer<void>();
    try {
      await _start(app);
      await tester.pump(doubleTapGuard);
      var seeks = 0;
      app.engine.beforeSeek = (_) =>
          seeks++ == 0 ? hold.future : Future.value();
      unawaited(app.services.player.setSpeed(1.2));
      await tester.pump();
      final track = tester.getRect(find.byKey(PlaybackTimeline.trackKey));
      final first = await tester.startGesture(track.center);
      await first.moveBy(const Offset(70, 0));
      await tester.pump();
      final preview = tester.widget<Text>(position).data;
      await first.up();
      await tester.pump(const Duration(seconds: 1));
      expect(tester.widget<Text>(position).data, preview);

      final second = await tester.startGesture(track.center);
      await second.moveBy(const Offset(-70, 0));
      await tester.pump();
      final newer = tester.widget<Text>(position).data;
      hold.complete();
      await tester.pump();
      expect(tester.widget<Text>(position).data, newer);
      await second.up();
      await tester.pumpAndSettle();
      expect(positionText(app.engine.position, padMinutes: true), newer);
    } finally {
      if (!hold.isCompleted) hold.complete();
      await app.finish();
    }
  });

  for (final (place, dx, skipLabel) in [
    ('the end', 1000.0, (AppLocalizations l) => l.skipBackValue(15)),
    (
      'where the player is',
      -1000.0,
      (AppLocalizations l) => l.skipForwardValue(30),
    ),
  ]) {
    testWidgets('a drag to $place shows later skips while its seek buffers', (
      tester,
    ) async {
      final app = await UiHarness.open(tester, size: const Size(392, 785));
      final position = find.byKey(PlaybackTimeline.positionKey);
      final release = Completer<void>();
      try {
        app.engine.duration = const Duration(minutes: 55);
        await _start(app);
        await tester.pump(doubleTapGuard);
        final track = tester.getRect(find.byKey(PlaybackTimeline.trackKey));
        Future<void> drag() async {
          final gesture = await tester.startGesture(track.center);
          await gesture.moveBy(Offset(dx, 0));
          await tester.pump();
          await gesture.up();
          await tester.pump();
        }

        if (dx < 0) {
          await drag();
          await tester.pumpAndSettle();
        }
        app.engine.beforeSeek = (_) => release.future;
        await drag();
        await tester.tap(
          find.widgetWithText(TextButton, skipLabel(app.strings)),
        );
        await tester.pump();
        expect(
          tester.widget<Text>(position).data,
          positionText(app.services.player.position.value, padMinutes: true),
        );
      } finally {
        if (!release.isCompleted) release.complete();
        await app.finish();
      }
    });
  }

  testWidgets('a newer drag to the same time outlives the older seek', (
    tester,
  ) async {
    final app = await UiHarness.open(tester, size: const Size(392, 785));
    final position = find.byKey(PlaybackTimeline.positionKey);
    final release = Completer<void>();
    try {
      await _start(app);
      await tester.pump(doubleTapGuard);
      app.engine.beforeSeek = (_) => release.future;
      final track = tester.getRect(find.byKey(PlaybackTimeline.trackKey));
      final first = await tester.startGesture(track.center);
      await first.moveBy(const Offset(70, 0));
      await tester.pump();
      await first.up();
      await tester.pump();
      final dragged = app.services.player.position.value;
      final shown = tester.widget<Text>(position).data;
      await tester.tap(
        find.widgetWithText(TextButton, app.strings.skipBackValue(15)),
      );
      await tester.pump();
      expect(tester.widget<Text>(position).data, isNot(shown));

      final second = await tester.startGesture(track.center);
      await second.moveBy(const Offset(70, 0));
      await tester.pump();
      app.engine.beforeSeek = null;
      release.complete();
      await tester.pump();
      expect(tester.widget<Text>(position).data, shown);
      await second.up();
      await tester.pumpAndSettle();
      expect(app.engine.position, dragged);
    } finally {
      if (!release.isCompleted) release.complete();
      await app.finish();
    }
  });

  testWidgets('a slider step during the position check uses the checked time', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final app = await UiHarness.open(tester, size: const Size(392, 785));
    final check = Completer<void>();
    try {
      await _start(app);
      await tester.pump(doubleTapGuard);
      await app.services.player.pause();
      await tester.pump();
      final library = app.services.library as DemoLibrary;
      (app.services.sync as DemoSyncService).beforePlay = (id) async {
        await check.future;
        library.applyChanges([
          EpisodeState(
            episodeId: id,
            positionMs: const Duration(minutes: 5).inMilliseconds,
            status: EpisodeStatus.none,
            updatedAt: nowUtc().add(const Duration(minutes: 1)),
          ),
        ]);
      };
      final play = app.services.player.play(101);
      await tester.pump();
      final node = tester.getSemantics(find.byKey(PlaybackTimeline.trackKey));
      node.owner!.performAction(node.id, SemanticsAction.increase);
      await tester.pump();

      check.complete();
      await play;
      await tester.pumpAndSettle();
      expect(app.engine.position, const Duration(minutes: 5, seconds: 10));
    } finally {
      if (!check.isCompleted) check.complete();
      await app.finish();
      semantics.dispose();
    }
  });

  testWidgets('quick phone skips show each target while the engine buffers', (
    tester,
  ) async {
    final app = await UiHarness.open(tester, size: const Size(392, 785));
    final release = Completer<void>();
    final positions = <Duration>[];
    try {
      await _start(app);
      await tester.pump(doubleTapGuard);
      app.engine.beforeSeek = (target) async {
        positions.add(target);
        app.engine.buffer();
        await release.future;
      };
      final skip = find.widgetWithText(
        TextButton,
        app.strings.skipBackValue(15),
      );
      final clock = find.byKey(PlaybackTimeline.positionKey);
      final start = app.engine.position;
      for (var press = 1; press <= 3; press++) {
        await tester.tap(skip);
        await tester.pump();
        final target = start - Duration(seconds: 15 * press);
        expect(app.services.player.isBuffering, isTrue);
        expect(find.text(app.strings.seekUnavailable), findsNothing);
        expect(
          tester.widget<Text>(clock).data,
          positionText(target, padMinutes: true),
        );
      }
      expect(positions, [start - const Duration(seconds: 15)]);
      release.complete();
      await tester.pumpAndSettle();
      expect(positions, [
        start - const Duration(seconds: 15),
        start - const Duration(seconds: 45),
      ]);
    } finally {
      if (!release.isCompleted) release.complete();
      await app.finish();
    }
  });

  for (final (phone, size, scale) in [
    ('HiBreak', const Size(392, 785), 1.8),
    ('Palma', palmaSize, palmaTextScale),
  ]) {
    for (final language in ['cs', 'en']) {
      testWidgets('the seek notice overlays the $phone player ($language)', (
        tester,
      ) async {
        final app = await UiHarness.open(
          tester,
          size: size,
          textScale: scale,
          locale: Locale(language),
          playerCover: true,
        );
        try {
          await app.mini(app.episode(101));
          await tester.pump(doubleTapGuard);
          final cover = find.byType(ColorFiltered);
          final skip = find.widgetWithText(
            TextButton,
            app.strings.skipBackValue(15),
          );
          final notice = find.widgetWithText(
            EinkError,
            app.strings.seekUnavailable,
          );
          List<Rect> rects() => [
            tester.getRect(cover),
            tester.getRect(find.byKey(PlaybackTimeline.trackKey)),
            tester.getRect(skip),
            tester.getRect(
              find.descendant(
                of: find.byType(PlayerPage),
                matching: find.byType(FilledButton),
              ),
            ),
            tester.getRect(
              find.widgetWithText(TextButton, app.strings.skipForwardValue(30)),
            ),
          ];
          final original = rects();

          await tester.tap(skip);
          await tester.pump();
          expect(app.services.player.current, isNull);
          expect(notice, findsOneWidget);
          expect(tester.getRect(notice).overlaps(original.first), isTrue);
          expect(rects(), original);
          expect(tester.takeException(), isNull);

          await tester.pump(const Duration(seconds: 3));
          await tester.tap(skip);
          await tester.pump(const Duration(milliseconds: 3999));
          expect(notice, findsOneWidget);
          expect(rects(), original);
          await tester.pump(const Duration(milliseconds: 1));
          expect(notice, findsNothing);
          expect(rects(), original);
        } finally {
          await app.finish();
        }
      });
    }
  }

  testWidgets('the PC seek notice replaces the second heading line', (
    tester,
  ) async {
    final app = await UiHarness.open(
      tester,
      size: dasungSize,
      desktopFont: font,
      playerCover: true,
    );
    final l = app.strings;
    final bar = find.byType(DesktopPlayer);
    Finder inBar(Finder finder) => find.descendant(of: bar, matching: finder);
    final skip = inBar(find.widgetWithText(EinkButton, l.skipBackValue(15)));
    final podcast = inBar(find.text(app.services.library.podcast(1)!.title));
    final notice = inBar(find.text(l.seekUnavailable));
    List<Rect> rects() => [
      tester.getRect(bar),
      tester.getRect(inBar(find.byKey(PlaybackTimeline.trackKey))),
      for (final label in [l.skipBackValue(15), l.play, l.skipForwardValue(30)])
        tester.getRect(inBar(find.widgetWithText(EinkButton, label))),
    ];
    try {
      await tester.pump(doubleTapGuard);
      final original = rects();
      final line = tester.getTopLeft(podcast);
      await tester.tap(skip);
      await tester.pump();
      expect(app.services.player.current, isNull);
      expect(notice, findsOneWidget);
      expect(podcast, findsNothing);
      expect(tester.getTopLeft(notice), line);
      final text = tester.widget<Text>(notice);
      expect(text.maxLines, 1);
      expect(text.overflow, TextOverflow.ellipsis);
      expect(rects(), original);

      await tester.pump(const Duration(seconds: 4));
      expect(notice, findsNothing);
      expect(podcast, findsOneWidget);
      expect(rects(), original);
    } finally {
      await app.finish();
    }
  });

  testWidgets('rebuffering keeps the mini player title and pause button', (
    tester,
  ) async {
    final app = await UiHarness.open(tester);
    try {
      await app.mini(app.strings.play);
      app.engine.buffer();
      await tester.pumpAndSettle();
      final mini = find.byType(MiniPlayer);
      expect(
        find.descendant(of: mini, matching: find.text(app.episode(101))),
        findsOneWidget,
      );
      expect(
        find.descendant(of: mini, matching: find.text(app.strings.pause)),
        findsOneWidget,
      );
      expect(find.text(app.strings.loadingPlayback), findsNothing);
    } finally {
      await app.finish();
    }
  });

  testWidgets('playback failures name the episode and retry through resume', (
    tester,
  ) async {
    final app = await UiHarness.open(tester);
    final l = app.strings;
    final player = app.services.player;
    final engine = app.engine;
    final failed = app.services.library.episode(201)!;
    final failure = StateError('Playback failed');
    Finder problem(String message) => find.text('${failed.title}\n$message');
    try {
      engine.loadError = failure;
      await expectLater(player.play(failed.id), throwsStateError);
      await tester.pumpAndSettle();
      expect(problem(l.playbackLoadFailed), findsOneWidget);
      await app.section(LibrarySection.newEpisodes);
      await app.openEpisode(failed.id);
      expect(
        find.text(
          '${failed.title}\n${l.playbackLoadFailed}',
          skipOffstage: false,
        ),
        findsOneWidget,
      );

      engine.loadError = null;
      await app.mini(failed.title);
      final loads = engine.loadCalls;
      await app.tapText(l.retry);
      expect(engine.loadCalls, loads + 1);
      expect(player.isPlaying, isTrue);
      expect(find.text(l.retry), findsNothing);

      engine.failStream();
      await tester.pumpAndSettle();
      expect(problem(l.playbackStreamFailed), findsOneWidget);

      await player.resume();
      engine.seekError = failure;
      await player.seekTo(const Duration(seconds: 30));
      await tester.pumpAndSettle();
      expect(problem(l.playbackSeekFailed), findsOneWidget);

      engine.seekError = null;
      engine.focusAvailable = false;
      await player.resume();
      await tester.pumpAndSettle();
      expect(problem(l.playbackFocusUnavailable), findsOneWidget);

      await app.back();
      (app.services.sync as DemoSyncService).setOffline();
      engine.loadError = failure;
      await expectLater(player.play(failed.id), throwsStateError);
      await tester.pumpAndSettle();
      expect(problem(l.playbackOffline), findsOneWidget);
    } finally {
      await app.finish();
    }
  });
}

Future<void> _start(UiHarness app) async {
  await app.mini(app.strings.play);
  await app.mini(app.episode(101));
}

class _PositionLibrary extends DemoLibrary {
  final positions = <Duration>[];

  @override
  Future<void> recordPosition(
    int episodeId,
    Duration position, {
    Duration? duration,
  }) {
    positions.add(position);
    return super.recordPosition(episodeId, position, duration: duration);
  }
}

MouseCursor _cursor() =>
    RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1)!;

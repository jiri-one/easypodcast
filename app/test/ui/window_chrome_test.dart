import 'dart:ui' show AppExitType;

import 'package:easypodcast/ui/account_pages.dart';
import 'package:easypodcast/ui/desktop_views.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/episode_page.dart';
import 'package:easypodcast/ui/episode_queue.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/player_views.dart';
import 'package:easypodcast/ui/window_chrome.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

import 'ui_test_support.dart';

void main() {
  final binding = ExitBinding();
  late String font;
  setUpAll(() async => font = await loadTestFonts());

  Future<UiHarness> open(
    WidgetTester tester, {
    Size size = dasungSize,
    bool loggedIn = true,
  }) => UiHarness.open(
    tester,
    size: size,
    locale: const Locale('en'),
    desktopFont: font,
    windowChrome: true,
    loggedIn: loggedIn,
  );

  const minimize = 'Minimize window';
  final close = withKeys('Close window', 'Ctrl+Q');

  bool resizable(WidgetTester tester) =>
      tester
          .widget<DragToResizeArea>(find.byType(DragToResizeArea))
          .enableResizeEdges ==
      null;

  testWidgets('Linux hides the GTK title bar and keeps closing to the app', (
    tester,
  ) async {
    const channel = MethodChannel('window_manager');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    });

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(await useWindowChrome(), isFalse);
    expect(calls, isEmpty);

    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(await useWindowChrome(), isTrue);
    expect(calls.map((call) => call.method), [
      'setTitleBarStyle',
      'setPreventClose',
    ]);
    expect(calls.first.arguments, containsPair('titleBarStyle', 'hidden'));
    expect(calls.last.arguments, {'isPreventClose': true});
  });

  testWidgets('the wide header moves, maximizes, and closes the window', (
    tester,
  ) async {
    final app = await open(tester);
    final header = find.byType(DesktopHeader);
    try {
      expect(
        find.descendant(of: header, matching: find.byTooltip(minimize)),
        findsOneWidget,
      );
      await app.tap(find.byTooltip(minimize));
      await app.tap(find.byTooltip('Maximize window'));
      expect(app.windowCalls, ['minimize', 'maximize']);
      expect(resizable(tester), isTrue);
      await app.windowEvent('maximize');
      expect(resizable(tester), isFalse);
      await app.tap(find.byTooltip('Restore window size'));
      expect(app.windowCalls.last, 'unmaximize');
      await app.windowEvent('unmaximize');
      expect(resizable(tester), isTrue);
      expect(find.byTooltip('Maximize window'), findsOneWidget);

      app.windowCalls.clear();
      final tabs = tester.getRect(
        find.descendant(
          of: header,
          matching: find.byType(SingleChildScrollView),
        ),
      );
      final free = Offset(tabs.right + 20, tabs.center.dy);
      await tester.dragFrom(free, const Offset(40, 0));
      expect(app.windowCalls, ['startDragging']);
      await tester.tapAt(free);
      await tester.pump(kDoubleTapMinTime);
      await tester.tapAt(free);
      await tester.pumpAndSettle();
      expect(app.windowCalls, ['startDragging', 'isMaximized', 'maximize']);

      // Only the free space waits for a second click.
      await tester.pump(doubleTapGuard);
      await tester.tap(
        find.descendant(of: header, matching: find.text('Queue')),
      );
      await tester.pump();
      expect(find.byType(EpisodeQueue), findsOneWidget);

      app.windowCalls.clear();
      await app.press(LogicalKeyboardKey.f5);
      final status = find.descendant(
        of: header,
        matching: find.textContaining(RegExp('fetched at|Refresh failed')),
      );
      await tester.dragFrom(tester.getCenter(status), const Offset(40, 0));
      expect(app.windowCalls, ['startDragging']);

      await app.section(LibrarySection.podcasts);
      final podcast = app.services.library.podcasts.first;
      await app.scrollToRow(podcast.title, find.byType(PodcastList));
      final pane = find.byType(EinkHeader).first;
      expect(
        find.descendant(of: pane, matching: find.text(podcast.title)),
        findsOneWidget,
      );
      expect(find.byTooltip(minimize), findsOneWidget);
      await tester.dragFrom(
        tester.getCenter(
          find.descendant(of: pane, matching: find.text(podcast.title)),
        ),
        const Offset(40, 0),
      );
      expect(app.windowCalls, ['startDragging']);

      binding.exits.clear();
      await app.tap(find.byTooltip(close));
      await app.windowEvent('close');
      expect(binding.exits, [AppExitType.cancelable, AppExitType.cancelable]);
    } finally {
      await app.finish();
    }
  });

  testWidgets('the top header of the phone layout carries the controls', (
    tester,
  ) async {
    final app = await open(tester, size: paperlikeSize);
    Finder top() => find.byType(EinkHeader).first;
    Future<void> drag(Finder finder) =>
        tester.dragFrom(tester.getCenter(finder), const Offset(40, 0));
    try {
      expect(
        find.descendant(of: top(), matching: find.byTooltip(minimize)),
        findsOneWidget,
      );
      final switcher = find.descendant(
        of: top(),
        matching: find.byType(TextButton),
      );
      final beside = tester.getRect(switcher).centerRight + const Offset(20, 0);
      await tester.dragFrom(beside, const Offset(40, 0));
      expect(app.windowCalls, ['startDragging']);
      await app.tap(switcher);
      expect(find.widgetWithText(EinkRow, 'Queue'), findsOneWidget);
      await app.press(LogicalKeyboardKey.escape);

      await app.press(LogicalKeyboardKey.arrowDown);
      await app.press(LogicalKeyboardKey.enter);
      expect(find.byType(EpisodePage), findsOneWidget);
      await drag(find.descendant(of: top(), matching: find.byType(Text)).first);
      expect(app.windowCalls, ['startDragging', 'startDragging']);
      await app.press(LogicalKeyboardKey.escape);

      final library = app.services.library;
      await app.mini(app.episode(library.inProgress.first.id));
      expect(find.byType(PlayerPage), findsOneWidget);
      expect(
        find.descendant(of: top(), matching: find.byTooltip(close)),
        findsOneWidget,
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets('the sign-in page carries the window controls', (tester) async {
    final app = await open(tester, loggedIn: false);
    try {
      expect(find.byType(LoginPage), findsOneWidget);
      expect(find.byTooltip(close), findsOneWidget);
      await tester.dragFrom(
        tester.getCenter(find.text(app.strings.signInTitle)),
        const Offset(40, 0),
      );
      await tester.pumpAndSettle();
      expect(app.windowCalls, ['startDragging']);
    } finally {
      await app.finish();
    }
  });

  testWidgets('the phone header is unchanged without the window chrome', (
    tester,
  ) async {
    final app = await UiHarness.open(tester, locale: const Locale('en'));
    final header = find.byType(EinkHeader).first;
    try {
      expect(find.byTooltip(minimize), findsNothing);
      expect(
        tester
            .getSize(
              find.descendant(of: header, matching: find.byType(TextButton)),
            )
            .width,
        tester.getSize(header).width,
      );
    } finally {
      await app.finish();
    }
  });
}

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
    loggedIn: loggedIn,
  );

  const drag = Offset(40, 0);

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
    await useWindowChrome();
    expect(calls, isEmpty);

    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await useWindowChrome();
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
    final l = app.strings;
    final header = find.byType(DesktopHeader);
    try {
      expect(
        find.descendant(of: header, matching: find.byTooltip(l.minimizeWindow)),
        findsOneWidget,
      );
      await app.tap(find.byTooltip(l.minimizeWindow));
      await app.tap(find.byTooltip(l.maximizeWindow));
      expect(app.windowCalls, ['minimize', 'maximize']);
      expect(resizable(tester), isTrue);
      await app.windowEvent('maximize');
      expect(resizable(tester), isFalse);
      await app.windowEvent('enter-full-screen');
      await app.windowEvent('leave-full-screen');
      expect(resizable(tester), isFalse);
      await app.tap(find.byTooltip(l.restoreWindow));
      expect(app.windowCalls.last, 'unmaximize');
      await app.windowEvent('unmaximize');
      expect(resizable(tester), isTrue);
      expect(find.byTooltip(l.maximizeWindow), findsOneWidget);
      await app.windowEvent('enter-full-screen');
      expect(resizable(tester), isFalse);
      await app.windowEvent('leave-full-screen');
      expect(resizable(tester), isTrue);

      app.windowCalls.clear();
      final tabs = tester.getRect(
        find.descendant(
          of: header,
          matching: find.byType(SingleChildScrollView),
        ),
      );
      final free = Offset(tabs.right + 20, tabs.center.dy);
      await tester.dragFrom(free, drag);
      expect(app.windowCalls, ['startDragging']);
      await tester.tapAt(free);
      await tester.pump(kDoubleTapMinTime);
      await tester.tapAt(free);
      await tester.pumpAndSettle();
      expect(app.windowCalls, ['startDragging', 'isMaximized', 'maximize']);

      // Only the free space waits for a second click.
      await tester.pump(doubleTapGuard);
      await tester.tap(
        find.descendant(of: header, matching: find.text(l.queue)),
      );
      await tester.pump();
      expect(find.byType(EpisodeQueue), findsOneWidget);

      app.windowCalls.clear();
      await app.press(LogicalKeyboardKey.f5);
      await tester.drag(
        find.descendant(
          of: header,
          matching: find.textContaining(
            RegExp('fetched at|${l.refreshFailedShort}'),
          ),
        ),
        drag,
      );
      expect(app.windowCalls, ['startDragging']);

      await app.section(LibrarySection.podcasts);
      final podcast = app.services.library.podcasts.first;
      await app.scrollToRow(podcast.title, find.byType(PodcastList));
      app.windowCalls.clear();
      await tester.drag(
        find.descendant(
          of: find.byType(EinkHeader).first,
          matching: find.text(podcast.title),
        ),
        drag,
      );
      expect(app.windowCalls, isEmpty);
      expect(find.byTooltip(l.minimizeWindow), findsOneWidget);

      binding.exits.clear();
      await app.tap(find.byTooltip(withKeys(l.closeWindow, 'Ctrl+Q')));
      await app.windowEvent('close');
      quitApp();
      quitApp();
      await tester.pump();
      expect(binding.exits, List.filled(3, AppExitType.cancelable));
    } finally {
      await app.finish();
    }
  });

  testWidgets('the top header of the phone layout carries the controls', (
    tester,
  ) async {
    final app = await open(tester, size: paperlikeSize);
    final l = app.strings;
    final top = find.byType(EinkHeader).first;
    try {
      expect(
        find.descendant(of: top, matching: find.byTooltip(l.minimizeWindow)),
        findsOneWidget,
      );
      final switcher = find.descendant(
        of: top,
        matching: find.byType(TextButton),
      );
      await tester.dragFrom(
        tester.getRect(switcher).centerRight + const Offset(20, 0),
        drag,
      );
      expect(app.windowCalls, ['startDragging']);
      await app.menu();
      expect(find.widgetWithText(EinkRow, l.queue), findsOneWidget);
      await app.press(LogicalKeyboardKey.escape);

      await app.press(LogicalKeyboardKey.arrowDown);
      await app.press(LogicalKeyboardKey.enter);
      expect(find.byType(EpisodePage), findsOneWidget);
      await tester.drag(
        find.descendant(of: top, matching: find.byType(Text)).first,
        drag,
      );
      expect(app.windowCalls, ['startDragging', 'startDragging']);
      await app.press(LogicalKeyboardKey.escape);

      final library = app.services.library;
      await app.mini(app.episode(library.inProgress.first.id));
      expect(find.byType(PlayerPage), findsOneWidget);
      expect(
        find.descendant(
          of: top,
          matching: find.byTooltip(withKeys(l.closeWindow, 'Ctrl+Q')),
        ),
        findsOneWidget,
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets('the sign-in page carries the window controls', (tester) async {
    final app = await open(tester, loggedIn: false);
    final l = app.strings;
    try {
      await app.tapText(l.connectServer);
      expect(find.byType(LoginPage), findsOneWidget);
      expect(find.byTooltip(withKeys(l.closeWindow, 'Ctrl+Q')), findsOneWidget);
      await tester.drag(find.text(l.signInTitle), drag);
      // Lets the double click's timer run out before the test ends.
      await tester.pumpAndSettle();
      expect(app.windowCalls, ['startDragging']);
      binding.exits.clear();
      await app.press(LogicalKeyboardKey.keyQ, control: true);
      expect(binding.exits, [AppExitType.cancelable]);
    } finally {
      await app.finish();
    }
  });

  testWidgets('the phone header is unchanged on Android', (tester) async {
    final app = await UiHarness.open(tester, locale: const Locale('en'));
    final header = find.byType(EinkHeader).first;
    try {
      expect(find.byTooltip(app.strings.minimizeWindow), findsNothing);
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

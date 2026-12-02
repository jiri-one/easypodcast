import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/ui/account_pages.dart';
import 'package:easypodcast/ui/desktop_views.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/episode_page.dart';
import 'package:easypodcast/ui/episode_queue.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/player_views.dart';
import 'package:easypodcast/ui/podcast_search_field.dart';
import 'package:easypodcast/ui/settings_pages.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test_support.dart';

// The stock test binding answers exit requests itself, before any channel.
class _ExitBinding extends AutomatedTestWidgetsFlutterBinding {
  final exits = <AppExitType>[];

  @override
  Future<AppExitResponse> exitApplication(
    AppExitType exitType, [
    int exitCode = 0,
  ]) async {
    exits.add(exitType);
    return AppExitResponse.cancel;
  }
}

void main() {
  final binding = _ExitBinding();
  late String font;
  setUpAll(() async => font = await loadTestFonts());

  Future<UiHarness> open(WidgetTester tester, {Size size = dasungSize}) =>
      UiHarness.open(
        tester,
        size: size,
        locale: const Locale('en'),
        desktopFont: font,
      );

  Future<void> press(
    WidgetTester tester,
    LogicalKeyboardKey key, {
    bool alt = false,
    bool control = false,
    bool shift = false,
  }) async {
    final modifiers = [
      if (control) LogicalKeyboardKey.controlLeft,
      if (alt) LogicalKeyboardKey.altLeft,
      if (shift) LogicalKeyboardKey.shiftLeft,
    ];
    for (final modifier in modifiers) {
      await tester.sendKeyDownEvent(modifier);
    }
    await tester.sendKeyEvent(key);
    for (final modifier in modifiers.reversed) {
      await tester.sendKeyUpEvent(modifier);
    }
    await tester.pumpAndSettle();
  }

  EpisodePage? detail(WidgetTester tester) {
    final page = find.byType(EpisodePage);
    return page.evaluate().isEmpty ? null : tester.widget<EpisodePage>(page);
  }

  testWidgets('Linux keys control playback, selection, and Back', (
    tester,
  ) async {
    final app = await open(tester);
    final player = app.services.player;
    final library = app.services.library;
    final l = app.strings;
    try {
      final first = library.inProgress.first.id;
      final initial = Duration(milliseconds: library.stateOf(first).positionMs);
      expect(find.byType(MiniPlayer), findsNothing);
      expect(find.byType(DesktopPlayer), findsOneWidget);
      expect(find.text(l.downloads), findsNothing);
      expect(find.text(l.sleep), findsNothing);
      expect(detail(tester)?.badge, l.inPlayer);
      await press(tester, LogicalKeyboardKey.space);
      expect(player.isPlaying, isTrue);
      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(player.position.value, initial + const Duration(seconds: 30));
      await press(tester, LogicalKeyboardKey.arrowLeft);
      expect(player.position.value, initial + const Duration(seconds: 15));
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(detail(tester)?.episode.id, first);
      expect(detail(tester)?.badge, isNull);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(detail(tester)?.episode.id, 204);
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(detail(tester)?.episode.id, first);
      await press(tester, LogicalKeyboardKey.escape);
      expect(detail(tester)?.badge, l.inPlayer);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.space);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(player.isPlaying, isFalse);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(detail(tester)?.episode.id, 204);
    } finally {
      await app.finish();
    }
  });

  testWidgets('Enter, Q, M, Delete, and Shift+F10 act on the selection', (
    tester,
  ) async {
    final app = await open(tester);
    final player = app.services.player;
    final library = app.services.library;
    final l = app.strings;
    bool queued(int id) => library.projectedQueue.any((item) => item.id == id);
    try {
      await press(tester, LogicalKeyboardKey.arrowDown);
      final id = detail(tester)!.episode.id;
      expect(library.stateOf(id).isInProgress, isTrue);

      await press(tester, LogicalKeyboardKey.delete);
      expect(find.text(l.dismissTitle), findsOneWidget);
      await app.dialog(l.cancel);
      expect(library.stateOf(id).isDismissed, isFalse);

      await press(tester, LogicalKeyboardKey.f10, shift: true);
      expect(
        find.descendant(
          of: find.byType(EinkDialogPanel),
          matching: find.text(app.episode(id)),
        ),
        findsOneWidget,
      );
      await app.dialog(l.close);

      expect(queued(id), isFalse);
      await press(tester, LogicalKeyboardKey.keyQ);
      expect(queued(id), isTrue);
      await press(tester, LogicalKeyboardKey.keyQ);
      expect(queued(id), isFalse);

      await press(tester, LogicalKeyboardKey.enter);
      expect(player.current?.id, id);
      expect(player.isPlaying, isTrue);

      await press(tester, LogicalKeyboardKey.keyM);
      expect(library.stateOf(id).isPlayed, isTrue);
      await press(tester, LogicalKeyboardKey.keyM);
      expect(library.stateOf(id).isPlayed, isFalse);
    } finally {
      await app.finish();
    }
  });

  testWidgets('Alt+number switches lists and Alt+arrows reorder the queue', (
    tester,
  ) async {
    final app = await open(tester);
    final library = app.services.library;
    List<int> queue() => [for (final item in library.projectedQueue) item.id];
    try {
      await press(tester, LogicalKeyboardKey.digit2, alt: true);
      expect(find.byType(EpisodeQueue), findsOneWidget);
      final order = queue();
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(detail(tester)?.episode.id, order.first);
      await press(tester, LogicalKeyboardKey.arrowDown, alt: true);
      expect(queue(), [order[1], order[0], ...order.skip(2)]);
      expect(detail(tester)?.episode.id, order.first);
      await press(tester, LogicalKeyboardKey.arrowUp, alt: true);
      expect(queue(), order);

      await press(tester, LogicalKeyboardKey.digit4, alt: true);
      expect(find.byType(PodcastList), findsOneWidget);
      await press(tester, LogicalKeyboardKey.digit3, alt: true);
      expect(
        tester.widget<EpisodeList>(find.byType(EpisodeList)).kind,
        EpisodeListKind.newEpisodes,
      );
      await press(tester, LogicalKeyboardKey.digit1, alt: true);
      expect(
        find.byKey(EpisodeRowKey(library.inProgress.first.id)),
        findsOneWidget,
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets('the podcast cursor previews About and Enter opens it', (
    tester,
  ) async {
    final app = await open(tester);
    final podcasts = PodcastList.sorted(app.services, 'en');
    Podcast? about() {
      final page = find.byType(AboutPodcastPage);
      return page.evaluate().isEmpty
          ? null
          : tester.widget<AboutPodcastPage>(page).podcast;
    }

    bool selected(int index) =>
        tester
            .widget<EinkRow>(find.byKey(PodcastRowKey(podcasts[index].id)))
            .selected ==
        true;
    try {
      await press(tester, LogicalKeyboardKey.digit4, alt: true);
      expect(about(), isNull);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(about()?.id, podcasts[1].id);
      expect(selected(1), isTrue);
      expect(selected(0), isFalse);

      await press(tester, LogicalKeyboardKey.enter);
      expect(
        find.widgetWithText(EinkHeader, podcasts[1].title),
        findsOneWidget,
      );
      expect(about()?.id, podcasts[1].id);
      await press(tester, LogicalKeyboardKey.arrowDown);
      final episode = detail(tester)!.episode;
      expect(episode.podcastId, podcasts[1].id);
      await press(tester, LogicalKeyboardKey.escape);
      expect(about()?.id, podcasts[1].id);
      await press(tester, LogicalKeyboardKey.escape);
      expect(find.byType(PodcastList), findsOneWidget);
      expect(selected(1), isTrue);

      await press(tester, LogicalKeyboardKey.f10, shift: true);
      expect(
        find.descendant(
          of: find.byType(EinkDialogPanel),
          matching: find.text(podcasts[1].title),
        ),
        findsOneWidget,
      );
      await app.dialog(app.strings.close);
    } finally {
      await app.finish();
    }
  });

  testWidgets('Ctrl+F searches and Down moves from the field to the results', (
    tester,
  ) async {
    final app = await open(tester);
    final field = find.descendant(
      of: find.byType(PodcastSearchField),
      matching: find.byType(TextField),
    );
    bool typing() => tester.widget<TextField>(field).focusNode!.hasFocus;
    try {
      await press(tester, LogicalKeyboardKey.keyF, control: true);
      expect(typing(), isTrue);
      await tester.enterText(field, 'poslední');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await press(tester, LogicalKeyboardKey.space);
      expect(app.services.player.isPlaying, isFalse);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(typing(), isFalse);
      expect(detail(tester)?.badge, isNull);
      final first = detail(tester)!.episode.id;
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(detail(tester)!.episode.id, isNot(first));
      await press(tester, LogicalKeyboardKey.escape);
      expect(detail(tester)?.badge, app.strings.inPlayer);
      await press(tester, LogicalKeyboardKey.escape);
      expect(field, findsNothing);
    } finally {
      await app.finish();
    }
  });

  testWidgets('menu keys open the help, the menu, pages, and quit', (
    tester,
  ) async {
    final app = await open(tester);
    final l = app.strings;
    try {
      await press(tester, LogicalKeyboardKey.f1);
      expect(find.byType(ShortcutTable), findsNWidgets(2));
      expect(find.text('Ctrl+Q'), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      expect(find.byType(ShortcutTable), findsNothing);

      await press(tester, LogicalKeyboardKey.f10);
      final add = find.widgetWithText(MenuItemButton, l.addPodcast);
      expect(add, findsOneWidget);
      final focused = FocusManager.instance.primaryFocus!.context!;
      expect(
        focused.findAncestorWidgetOfExactType<MenuItemButton>(),
        same(tester.widget<MenuItemButton>(add)),
      );
      await press(tester, LogicalKeyboardKey.f10);
      expect(add, findsNothing);

      await press(tester, LogicalKeyboardKey.keyN, control: true);
      expect(find.byType(AddPodcastPage), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      expect(find.byType(AddPodcastPage), findsNothing);

      await press(tester, LogicalKeyboardKey.comma, control: true);
      expect(find.byType(SettingsPage), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      expect(find.byType(SettingsPage), findsNothing);

      await press(tester, LogicalKeyboardKey.keyQ, control: true);
      expect(binding.exits, [AppExitType.cancelable]);
    } finally {
      await app.finish();
    }
  });

  testWidgets('a narrow Linux window keeps the phone layout and the keys', (
    tester,
  ) async {
    final app = await open(tester, size: paperlikeSize);
    final library = app.services.library;
    final second = library.inProgress[1];
    bool selected() =>
        tester.widget<EinkRow>(find.byKey(EpisodeRowKey(second.id))).selected ==
        true;
    try {
      expect(find.byType(DesktopHeader), findsNothing);
      expect(find.byType(MiniPlayer), findsOneWidget);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(selected(), isTrue);
      expect(find.byType(EpisodePage), findsNothing);
      await press(tester, LogicalKeyboardKey.enter);
      expect(detail(tester)?.episode.id, second.id);
      expect(detail(tester)?.desktopPanel, isFalse);
      await press(tester, LogicalKeyboardKey.escape);
      expect(find.byType(EpisodePage), findsNothing);
      expect(selected(), isTrue);

      await press(tester, LogicalKeyboardKey.f1);
      expect(find.byType(ShortcutTable), findsOneWidget);
      expect(find.text('F10'), findsNothing);
      expect(
        tester.getSize(find.byType(ShortcutTable)).width,
        greaterThan(600),
      );
      await press(tester, LogicalKeyboardKey.escape);
      expect(find.byType(ShortcutTable), findsNothing);

      await press(tester, LogicalKeyboardKey.f10);
      expect(find.byType(MenuItemButton), findsNothing);
      await press(tester, LogicalKeyboardKey.digit2, alt: true);
      expect(find.byType(EpisodeQueue), findsOneWidget);
    } finally {
      await app.finish();
    }
  });
}

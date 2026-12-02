import 'dart:ui' show AppExitType;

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

void main() {
  final binding = ExitBinding();
  late String font;
  setUpAll(() async => font = await loadTestFonts());

  Future<UiHarness> open(WidgetTester tester, {Size size = dasungSize}) =>
      UiHarness.open(
        tester,
        size: size,
        locale: const Locale('en'),
        desktopFont: font,
      );

  T? shown<T extends Widget>(WidgetTester tester) {
    final found = find.byType(T);
    return found.evaluate().isEmpty ? null : tester.widget<T>(found);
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
      expect(shown<EpisodePage>(tester)?.badge, l.inPlayer);
      await app.press(LogicalKeyboardKey.space);
      expect(player.isPlaying, isTrue);
      await app.press(LogicalKeyboardKey.arrowRight);
      expect(player.position.value, initial + const Duration(seconds: 30));
      await app.press(LogicalKeyboardKey.arrowLeft);
      expect(player.position.value, initial + const Duration(seconds: 15));
      await app.press(LogicalKeyboardKey.arrowDown);
      expect(shown<EpisodePage>(tester)?.episode.id, first);
      expect(shown<EpisodePage>(tester)?.badge, isNull);
      await app.press(LogicalKeyboardKey.arrowDown);
      expect(shown<EpisodePage>(tester)?.episode.id, 204);
      await app.press(LogicalKeyboardKey.arrowUp);
      expect(shown<EpisodePage>(tester)?.episode.id, first);
      await app.press(LogicalKeyboardKey.escape);
      expect(shown<EpisodePage>(tester)?.badge, l.inPlayer);

      for (final key in [
        LogicalKeyboardKey.space,
        LogicalKeyboardKey.arrowDown,
      ]) {
        await tester.sendKeyDownEvent(key);
        await tester.sendKeyRepeatEvent(key);
        await tester.sendKeyUpEvent(key);
      }
      await tester.pumpAndSettle();
      expect(player.isPlaying, isFalse);
      expect(shown<EpisodePage>(tester)?.episode.id, first);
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
      await app.press(LogicalKeyboardKey.arrowDown);
      final id = shown<EpisodePage>(tester)!.episode.id;
      expect(library.stateOf(id).isInProgress, isTrue);
      expect(find.byTooltip(withKeys(l.addToQueue, 'Q')), findsOneWidget);
      expect(find.byTooltip(withKeys(l.markPlayed, 'M')), findsOneWidget);
      expect(find.byTooltip(withKeys(l.dismiss, 'Delete')), findsOneWidget);

      await app.press(LogicalKeyboardKey.delete);
      expect(find.text(l.dismissTitle), findsOneWidget);
      await app.dialog(l.cancel);
      expect(library.stateOf(id).isDismissed, isFalse);

      await app.press(LogicalKeyboardKey.f10, shift: true);
      expect(
        find.descendant(
          of: find.byType(EinkDialogPanel),
          matching: find.text(app.episode(id)),
        ),
        findsOneWidget,
      );
      await app.dialog(l.close);

      expect(queued(id), isFalse);
      await app.press(LogicalKeyboardKey.keyQ);
      expect(queued(id), isTrue);
      await app.press(LogicalKeyboardKey.keyQ);
      expect(queued(id), isFalse);

      await app.press(LogicalKeyboardKey.enter);
      expect(player.current?.id, id);
      expect(player.isPlaying, isTrue);

      await app.press(LogicalKeyboardKey.keyM);
      expect(library.stateOf(id).isPlayed, isTrue);
      expect(find.byTooltip(withKeys(l.dismiss, 'Delete')), findsNothing);
      await app.press(LogicalKeyboardKey.delete);
      expect(library.stateOf(id).isPlayed, isTrue);
      await app.press(LogicalKeyboardKey.keyM);
      expect(library.stateOf(id).isPlayed, isFalse);
    } finally {
      await app.finish();
    }
  });

  testWidgets('the arrows keep the row in view and go on after M', (
    tester,
  ) async {
    final app = await open(tester);
    List<int> rows() => [
      for (final episode
          in tester.widget<EpisodeList>(find.byType(EpisodeList)).episodes)
        episode.id,
    ];
    int? opened() => shown<EpisodePage>(tester)?.episode.id;
    try {
      await app.press(LogicalKeyboardKey.digit3, alt: true);
      final before = rows();
      for (var i = 0; i < 3; i++) {
        await app.press(LogicalKeyboardKey.arrowDown);
      }
      expect(opened(), before[2]);
      await app.press(LogicalKeyboardKey.keyM);
      expect(rows(), isNot(contains(before[2])));
      await app.press(LogicalKeyboardKey.arrowDown);
      expect(opened(), before[3]);
      await app.press(LogicalKeyboardKey.keyM);
      await app.press(LogicalKeyboardKey.arrowUp);
      expect(opened(), before[1]);

      for (var i = 0; i < 12; i++) {
        await app.press(LogicalKeyboardKey.arrowDown);
      }
      expect(opened(), rows()[13]);
      expect(
        find.byKey(EpisodeRowKey(opened()!)).hitTestable(),
        findsOneWidget,
      );

      final list = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(EpisodeList),
          matching: find.byType(Scrollable),
        ),
      );
      list.position.jumpTo(list.position.maxScrollExtent);
      await tester.pumpAndSettle();
      await app.press(LogicalKeyboardKey.arrowDown);
      expect(
        find.byKey(EpisodeRowKey(opened()!)).hitTestable(),
        findsOneWidget,
      );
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
      // Stands for the ě that the Czech layout types on the 2 key; the test
      // keyboard has no code for ě.
      await app.press(
        LogicalKeyboardKey.keyE,
        alt: true,
        physicalKey: PhysicalKeyboardKey.digit2,
      );
      expect(find.byType(EpisodeQueue), findsOneWidget);
      final order = queue();
      await app.press(LogicalKeyboardKey.arrowDown);
      expect(shown<EpisodePage>(tester)?.episode.id, order.first);
      await app.press(LogicalKeyboardKey.arrowDown, alt: true);
      expect(queue(), [order[1], order[0], ...order.skip(2)]);
      expect(shown<EpisodePage>(tester)?.episode.id, order.first);
      await app.press(LogicalKeyboardKey.arrowUp, alt: true);
      expect(queue(), order);

      await app.press(LogicalKeyboardKey.digit4, alt: true);
      expect(find.byType(PodcastList), findsOneWidget);
      await app.press(LogicalKeyboardKey.digit3, alt: true);
      expect(
        tester.widget<EpisodeList>(find.byType(EpisodeList)).kind,
        EpisodeListKind.newEpisodes,
      );
      await app.press(LogicalKeyboardKey.digit1, alt: true);
      expect(
        find.byKey(EpisodeRowKey(library.inProgress.first.id)),
        findsOneWidget,
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets('Ctrl+Page Up and Ctrl+Page Down step through the lists', (
    tester,
  ) async {
    final app = await open(tester);
    LibrarySection? current() =>
        tester.widget<DesktopHeader>(find.byType(DesktopHeader)).current;
    try {
      for (final list in [
        LibrarySection.queue,
        LibrarySection.newEpisodes,
        LibrarySection.podcasts,
        LibrarySection.inProgress,
      ]) {
        await app.press(LogicalKeyboardKey.pageDown, control: true);
        expect(current(), list);
      }
      await app.press(LogicalKeyboardKey.pageUp, control: true);
      expect(current(), LibrarySection.podcasts);
      expect(find.byType(PodcastList), findsOneWidget);
      await app.press(LogicalKeyboardKey.pageUp, control: true);
      expect(current(), LibrarySection.newEpisodes);
      await app.press(LogicalKeyboardKey.pageDown);
      expect(current(), LibrarySection.newEpisodes);

      await app.press(LogicalKeyboardKey.keyF, control: true);
      expect(current(), isNull);
      expect(find.byType(PodcastSearchField), findsOneWidget);
      await app.press(
        LogicalKeyboardKey.question,
        shift: true,
        physicalKey: PhysicalKeyboardKey.slash,
        platform: 'web',
      );
      expect(find.byType(ShortcutTable), findsNothing);
      await app.press(LogicalKeyboardKey.pageDown, control: true);
      expect(current(), LibrarySection.podcasts);
      expect(find.byType(PodcastSearchField), findsNothing);
    } finally {
      await app.finish();
    }
  });

  testWidgets('Enter on a focused tab presses only the tab', (tester) async {
    final app = await open(tester);
    final tab = find.byTooltip(withKeys(app.strings.queue, 'Alt+2'));
    try {
      await app.press(LogicalKeyboardKey.arrowDown);
      for (final (key, alt) in [
        (LogicalKeyboardKey.digit3, true),
        (LogicalKeyboardKey.pageDown, false),
      ]) {
        Focus.of(
          tester.element(
            find.descendant(of: tab, matching: find.text(app.strings.queue)),
          ),
        ).requestFocus();
        await tester.pump();
        await app.press(LogicalKeyboardKey.enter);
        expect(find.byType(EpisodeQueue), findsOneWidget);
        expect(app.services.player.isPlaying, isFalse);
        await app.press(key, alt: alt, control: !alt);
        await app.press(LogicalKeyboardKey.enter);
        expect(
          tester.widget<DesktopHeader>(find.byType(DesktopHeader)).current,
          LibrarySection.newEpisodes,
        );
      }
    } finally {
      await app.finish();
    }
  });

  testWidgets('the podcast cursor previews About and Enter opens it', (
    tester,
  ) async {
    final app = await open(tester);
    final podcasts = PodcastList.sorted(app.services, 'en');
    Podcast? about() => shown<AboutPodcastPage>(tester)?.podcast;

    bool selected(int index) =>
        tester
            .widget<EinkRow>(find.byKey(PodcastRowKey(podcasts[index].id)))
            .selected ==
        true;
    try {
      await app.press(LogicalKeyboardKey.digit4, alt: true);
      expect(about(), isNull);
      await app.press(LogicalKeyboardKey.arrowDown);
      await app.press(LogicalKeyboardKey.arrowDown);
      expect(about()?.id, podcasts[1].id);
      expect(selected(1), isTrue);
      expect(selected(0), isFalse);

      await app.press(LogicalKeyboardKey.enter);
      expect(
        find.widgetWithText(EinkHeader, podcasts[1].title),
        findsOneWidget,
      );
      expect(about()?.id, podcasts[1].id);
      await app.press(LogicalKeyboardKey.arrowDown);
      final episode = shown<EpisodePage>(tester)!.episode;
      expect(episode.podcastId, podcasts[1].id);
      await app.press(LogicalKeyboardKey.escape);
      expect(about()?.id, podcasts[1].id);
      await app.press(LogicalKeyboardKey.escape);
      expect(find.byType(PodcastList), findsOneWidget);
      expect(selected(1), isTrue);

      await app.press(LogicalKeyboardKey.f10, shift: true);
      expect(
        find.descendant(
          of: find.byType(EinkDialogPanel),
          matching: find.text(podcasts[1].title),
        ),
        findsOneWidget,
      );
      await app.dialog(app.strings.close);

      await app.services.library.unsubscribe(podcasts[1].id);
      await tester.pumpAndSettle();
      expect(about(), isNull);
      await app.press(LogicalKeyboardKey.enter);
      expect(find.widgetWithText(EinkHeader, podcasts[1].title), findsNothing);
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
      await app.press(LogicalKeyboardKey.keyF, control: true);
      expect(typing(), isTrue);
      await tester.enterText(field, 'poslední');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await app.press(LogicalKeyboardKey.space);
      await app.press(LogicalKeyboardKey.digit2);
      expect(app.services.player.isPlaying, isFalse);
      expect(find.byType(EpisodeQueue), findsNothing);
      await app.press(LogicalKeyboardKey.arrowDown);
      expect(typing(), isFalse);
      expect(shown<EpisodePage>(tester)?.badge, isNull);
      final first = shown<EpisodePage>(tester)!.episode.id;
      await app.press(LogicalKeyboardKey.arrowDown);
      expect(shown<EpisodePage>(tester)!.episode.id, isNot(first));
      await app.press(LogicalKeyboardKey.escape);
      expect(shown<EpisodePage>(tester)?.badge, app.strings.inPlayer);
      await app.press(LogicalKeyboardKey.escape);
      expect(field, findsNothing);

      final podcast = app.services.library.podcasts.first.title;
      await app.press(LogicalKeyboardKey.keyF, control: true);
      await tester.enterText(field, podcast);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await app.tap(find.widgetWithText(EinkRow, podcast).first);
      expect(field, findsNothing);
      await app.tap(find.byTooltip(withKeys(app.strings.search, 'Ctrl+F')));
      expect(tester.widget<TextField>(field).controller!.text, podcast);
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
      await app.press(LogicalKeyboardKey.f1);
      expect(find.byType(ShortcutTable), findsNWidgets(2));
      expect(find.text('Ctrl+Q'), findsOneWidget);
      for (final keys in [
        'Ctrl+Page Up',
        'Ctrl+Page Down',
        'F5 / Ctrl+R',
        'F1 / Ctrl+?',
      ]) {
        expect(find.text(keys), findsOneWidget);
      }
      tester.view.physicalSize = paperlikeSize;
      await tester.pumpAndSettle();
      expect(find.byType(ShortcutTable), findsOneWidget);
      expect(find.text('F10'), findsNothing);
      tester.view.physicalSize = dasungSize;
      await tester.pumpAndSettle();
      await app.press(LogicalKeyboardKey.escape);
      expect(find.byType(ShortcutTable), findsNothing);
      // As GTK sends Ctrl+Shift+/, or Ctrl+Shift+, on Czech QWERTZ; Linux
      // key simulation has no code for ?.
      for (final key in [
        PhysicalKeyboardKey.slash,
        PhysicalKeyboardKey.comma,
      ]) {
        await app.press(
          LogicalKeyboardKey.question,
          control: true,
          shift: true,
          physicalKey: key,
          platform: 'web',
        );
        expect(find.byType(ShortcutTable), findsNWidgets(2));
        await app.press(LogicalKeyboardKey.escape);
      }

      await app.press(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.f10);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.f10);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.f10);
      await tester.pumpAndSettle();
      final add = find.widgetWithText(MenuItemButton, l.addPodcast);
      expect(add, findsOneWidget);
      final focused = FocusManager.instance.primaryFocus!.context!;
      expect(
        focused.findAncestorWidgetOfExactType<MenuItemButton>(),
        same(tester.widget<MenuItemButton>(add)),
      );
      await app.press(LogicalKeyboardKey.f10, shift: true);
      expect(find.byType(EinkDialogPanel), findsNothing);
      await app.press(LogicalKeyboardKey.f10);
      expect(add, findsNothing);
      await app.press(LogicalKeyboardKey.f10);
      await app.press(LogicalKeyboardKey.space);
      expect(app.services.player.isPlaying, isFalse);
      expect(find.byType(AddPodcastPage), findsOneWidget);
      await app.press(LogicalKeyboardKey.escape);
      expect(find.byType(AddPodcastPage), findsNothing);

      await app.press(LogicalKeyboardKey.keyN, control: true);
      expect(find.byType(AddPodcastPage), findsOneWidget);
      await app.press(LogicalKeyboardKey.escape);
      expect(find.byType(AddPodcastPage), findsNothing);

      await app.press(LogicalKeyboardKey.comma, control: true);
      expect(find.byType(SettingsPage), findsOneWidget);
      await app.tap(
        find.descendant(
          of: find.byType(DesktopPlayer),
          matching: find.byType(TextButton),
        ),
      );
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(shown<EpisodePage>(tester)?.badge, isNull);
      await app.press(LogicalKeyboardKey.escape);
      await app.press(LogicalKeyboardKey.escape);
      expect(find.byType(SettingsPage), findsNothing);

      await app.press(LogicalKeyboardKey.keyQ, control: true);
      expect(binding.exits, [AppExitType.cancelable]);
    } finally {
      await app.finish();
    }
  });

  for (final size in [paperlikeSize, dasungSize]) {
    testWidgets(
      'a podcast added from Settings takes the arrows at ${size.width} px',
      (tester) async {
        final app = await open(tester, size: size);
        final library = app.services.library;
        final podcast = library.podcasts.first;
        final first = library.episodesOf(podcast.id).first;
        final page = find.byType(AddPodcastPage);
        try {
          await app.section(LibrarySection.podcasts);
          await app.scrollToRow(podcast.title, find.byType(PodcastList));
          await app.press(LogicalKeyboardKey.comma, control: true);
          await app.press(LogicalKeyboardKey.keyN, control: true);
          await tester.enterText(
            find.descendant(of: page, matching: find.byType(TextField)).last,
            podcast.feedUrl,
          );
          await app.tap(
            find.descendant(
              of: page,
              matching: find.widgetWithText(EinkButton, app.strings.addPodcast),
            ),
            within: page,
          );
          expect(
            find.widgetWithText(EinkHeader, podcast.title),
            findsOneWidget,
          );
          await app.press(LogicalKeyboardKey.arrowDown);
          expect(
            tester
                .widget<EinkRow>(find.byKey(EpisodeRowKey(first.id)))
                .selected,
            isTrue,
          );
          await app.tap(find.widgetWithIcon(IconButton, Icons.arrow_back));
          expect(find.byType(SettingsPage), findsOneWidget);
        } finally {
          await app.finish();
        }
      },
    );
  }

  testWidgets('Ctrl+F and Ctrl+, uncover their pages in a narrow window', (
    tester,
  ) async {
    final app = await open(tester, size: paperlikeSize);
    final field = find.descendant(
      of: find.byType(PodcastSearchField),
      matching: find.byType(TextField),
    );
    try {
      await app.press(LogicalKeyboardKey.keyF, control: true);
      await tester.enterText(field, 'poslední');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      await app.press(LogicalKeyboardKey.arrowDown);
      await app.press(LogicalKeyboardKey.enter);
      expect(find.byType(EpisodePage), findsOneWidget);
      await app.press(LogicalKeyboardKey.keyF, control: true);
      expect(find.byType(EpisodePage), findsNothing);
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
      expect(find.text('poslední'), findsOneWidget);

      await app.press(LogicalKeyboardKey.comma, control: true);
      await app.press(LogicalKeyboardKey.keyN, control: true);
      expect(find.byType(AddPodcastPage), findsOneWidget);
      await app.press(LogicalKeyboardKey.comma, control: true);
      expect(find.byType(AddPodcastPage), findsNothing);
      expect(find.byType(SettingsPage), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  testWidgets('an open page keeps its draft across 42 em', (tester) async {
    final app = await open(tester, size: paperlikeSize);
    const address = 'https://example.com/feed.xml';
    try {
      await app.press(LogicalKeyboardKey.keyN, control: true);
      await tester.enterText(
        find
            .descendant(
              of: find.byType(AddPodcastPage),
              matching: find.byType(TextField),
            )
            .last,
        address,
      );
      for (final size in [dasungSize, paperlikeSize]) {
        tester.view.physicalSize = size;
        await tester.pumpAndSettle();
        expect(find.text(address), findsOneWidget);
      }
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
      await app.press(LogicalKeyboardKey.arrowDown);
      await app.press(LogicalKeyboardKey.arrowDown);
      expect(selected(), isTrue);
      expect(find.byType(EpisodePage), findsNothing);
      await app.press(LogicalKeyboardKey.enter);
      expect(shown<EpisodePage>(tester)?.episode.id, second.id);
      expect(shown<EpisodePage>(tester)?.desktopPanel, isFalse);
      await app.press(LogicalKeyboardKey.escape);
      expect(find.byType(EpisodePage), findsNothing);
      expect(selected(), isTrue);

      await app.press(LogicalKeyboardKey.f1);
      expect(find.byType(ShortcutTable), findsOneWidget);
      expect(find.text('F10'), findsNothing);
      expect(
        tester.getSize(find.byType(ShortcutTable)).width,
        greaterThan(600),
      );
      await app.press(LogicalKeyboardKey.escape);
      expect(find.byType(ShortcutTable), findsNothing);

      await app.press(LogicalKeyboardKey.f10);
      expect(find.byType(MenuItemButton), findsNothing);
      await app.press(LogicalKeyboardKey.digit2, alt: true);
      expect(find.byType(EpisodeQueue), findsOneWidget);
      await app.press(LogicalKeyboardKey.pageDown, control: true);
      expect(
        tester.widget<EpisodeList>(find.byType(EpisodeList)).kind,
        EpisodeListKind.newEpisodes,
      );
      await app.press(LogicalKeyboardKey.pageUp, control: true);
      expect(find.byType(EpisodeQueue), findsOneWidget);

      await app.menu();
      tester.view.physicalSize = dasungSize;
      await tester.pumpAndSettle();
      await app.press(LogicalKeyboardKey.arrowDown);
      expect(
        shown<EpisodePage>(tester)?.episode.id,
        library.projectedQueue.first.id,
      );
    } finally {
      await app.finish();
    }
  });
}

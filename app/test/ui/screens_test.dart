import 'dart:async';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/downloads.dart';
import 'package:easypodcast/ui/account_pages.dart';
import 'package:easypodcast/ui/desktop_views.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/episode_page.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/plain_links.dart';
import 'package:easypodcast/ui/player_views.dart';
import 'package:easypodcast/ui/settings_pages.dart';
import 'package:easypodcast/ui/theme.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'fixtures/demo_library.dart';
import 'fixtures/demo_sync.dart';
import 'ui_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String font;
  setUpAll(() async => font = await loadTestFonts());

  for (final locale in const [Locale('cs'), Locale('en')]) {
    for (final (size, desktop, textScale) in const [
      (Size(392, 785), false, 1.8),
      (Size(360, 720), false, 1.8),
      (palmaSize, false, palmaTextScale),
      (paperlikeSize, true, 1.8),
      (Size(1160, 760), true, 1.8),
      (dasungSize, true, 1.8),
    ]) {
      testWidgets('all $locale screens fit at ${size.width} × ${size.height}', (
        tester,
      ) async {
        final app = await UiHarness.open(
          tester,
          size: size,
          locale: locale,
          textScale: textScale,
          desktopFont: desktop ? font : null,
          playerCover: true,
        );
        final wide = find.byType(DesktopHeader).evaluate().isNotEmpty;
        expect(wide, desktop && size.width > 1152);
        Future<void> check(String name) async {
          expect(tester.takeException(), isNull, reason: name);
          _checkTextLayout(name);
          final loggedIn = app.services.sync.isLoggedIn;
          final mini = find.byType(MiniPlayer);
          if (wide) {
            final actions = find.descendant(
              of: find.byType(EpisodePage),
              matching: find.byType(EinkButton),
            );
            for (var i = 1; i < actions.evaluate().length; i++) {
              final above = tester.getRect(actions.at(i - 1));
              final rect = tester.getRect(actions.at(i));
              expect(rect.left, above.left, reason: name);
              expect(rect.width, above.width, reason: name);
              expect(rect.top, greaterThan(above.bottom), reason: name);
            }
            expect(mini, findsNothing, reason: name);
            expect(
              find.byType(DesktopPlayer),
              loggedIn ? findsOneWidget : findsNothing,
              reason: name,
            );
          } else if (!loggedIn ||
              find.byType(PlayerPage).evaluate().isNotEmpty) {
            expect(mini, findsNothing, reason: name);
          } else {
            expect(mini, findsOneWidget, reason: name);
            final bar = tester.getRect(mini);
            expect(bar.height, isPositive, reason: name);
            expect(
              bar.bottom,
              lessThanOrEqualTo(size.height - tester.view.viewInsets.bottom),
              reason: name,
            );
            expect(
              tester.getBottomLeft(find.bySubtype<ScrollView>().first).dy,
              lessThanOrEqualTo(bar.top),
              reason: name,
            );
            final progress = tester.getRect(
              find.byKey(const ValueKey('mini-progress')),
            );
            expect(progress.height, 8, reason: name);
            for (final part in [TextButton, FilledButton]) {
              final top = tester.getTopLeft(
                find.descendant(of: mini, matching: find.byType(part)),
              );
              expect(top.dy, greaterThan(progress.bottom), reason: name);
            }
          }
        }

        try {
          await app.section(LibrarySection.search);
          await tester.enterText(find.byType(TextField), 'poslední');
          await tester.pump(const Duration(milliseconds: 400));
          await tester.pumpAndSettle();
          await check('global search');
          await app.back();

          if (wide) {
            for (final section in [
              app.strings.inProgress,
              app.strings.queue,
              app.strings.newEpisodes,
              app.strings.podcasts,
            ]) {
              final tab = find.descendant(
                of: find.byType(DesktopHeader),
                matching: find.text(section),
              );
              final scale = MediaQuery.textScalerOf(tester.element(tab));
              expect(
                tester.getSize(tab).height,
                lessThan(scale.scale(detailStyle.fontSize!) * 1.5),
              );
              expect(tester.getRect(tab).left, greaterThanOrEqualTo(0));
            }
            await tourDesktop(app, check);
          } else if (desktop) {
            await tourLinuxNarrow(app, check);
          } else {
            await tourPhone(app, check);
          }
        } finally {
          await app.finish();
        }
      });
    }
  }

  testWidgets('the mini player stays usable on episode pages', (tester) async {
    final app = await _phone(tester, library: _LongDescriptionLibrary());
    final player = app.services.player;
    final library = app.services.library;
    final page = find.byType(EpisodePage);
    final mini = find.byType(MiniPlayer);
    try {
      await app.mini(app.strings.play);
      expect(player.isPlaying, isTrue);
      expect(player.current?.id, 101);
      await app.section(LibrarySection.podcasts);
      await app.scrollToRow(
        library.podcast(library.episode(204)!.podcastId)!.title,
        find.byType(PodcastList),
      );
      await app.scrollToRow(app.episode(204), find.byType(EpisodeList));
      final bar = tester.getRect(mini);
      final description = find.byType(PlainLinks);
      await app.scrollTo(description, page);
      final scrollable = find.descendant(
        of: page,
        matching: find.byType(Scrollable),
      );
      final position = tester.state<ScrollableState>(scrollable).position;
      expect(
        position.maxScrollExtent,
        greaterThan(tester.view.physicalSize.height),
      );
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(tester.getBottomLeft(description).dy, lessThan(bar.top));

      await app.mini(app.strings.pause);
      expect(player.isPlaying, isFalse);
      expect(player.current?.id, 101);
      expect(tester.widget<EpisodePage>(page).episode.id, 204);
      final end = position.pixels;
      await app.mini(app.episode(101));
      expect(find.byType(PlayerPage), findsOneWidget);
      expect(find.widgetWithText(UnderlinedText, app.episode(101)), findsOne);
      expect(mini, findsNothing);
      expect(page, findsNothing);
      await app.back();
      expect(tester.widget<EpisodePage>(page).episode.id, 204);
      expect(tester.state<ScrollableState>(scrollable).position.pixels, end);
    } finally {
      await app.finish();
    }
  });

  testWidgets('a page the player opened leads back to that player', (
    tester,
  ) async {
    final app = await _phone(tester);
    final title = app.episode(101);
    try {
      await app.mini(app.strings.play);
      await app.mini(title);
      await app.tapText(title);
      expect(find.byType(EpisodePage), findsOneWidget);
      await app.mini(title);
      expect(find.byType(PlayerPage), findsOneWidget);
      await app.back();
      expect(
        find.widgetWithText(EinkHeader, app.strings.inProgress),
        findsOneWidget,
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets('a double tap on the mini player opens one player', (
    tester,
  ) async {
    final app = await _phone(tester);
    final title = find.descendant(
      of: find.byType(MiniPlayer),
      matching: find.text(app.episode(101)),
    );
    try {
      await app.mini(app.strings.play);
      await tester.tap(title);
      await tester.tap(title);
      await tester.pumpAndSettle();
      expect(find.byType(PlayerPage), findsOneWidget);
      await app.back();
      expect(find.byType(PlayerPage), findsNothing);
    } finally {
      await app.finish();
    }
  });

  testWidgets('Back from the player returns a list to the same place', (
    tester,
  ) async {
    final app = await _phone(tester);
    final list = find.byType(PodcastList);
    final scrollable = find.descendant(
      of: list,
      matching: find.byType(Scrollable),
    );
    try {
      await app.section(LibrarySection.podcasts);
      final position = tester.state<ScrollableState>(scrollable).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      final end = position.pixels;
      expect(end, greaterThan(0));
      await app.mini(app.episode(101));
      expect(list, findsNothing);
      await app.back();
      expect(tester.state<ScrollableState>(scrollable).position.pixels, end);
    } finally {
      await app.finish();
    }
  });

  testWidgets('mini player checks and resumes a stored position with one tap', (
    tester,
  ) async {
    final app = await _phone(tester);
    final player = app.services.player;
    final library = app.services.library;
    final l = app.strings;
    final episode = library.inProgress.first;
    final stored = Duration(
      milliseconds: library.stateOf(episode.id).positionMs,
    );
    final check = Completer<void>();
    final sync = app.services.sync as DemoSyncService;
    sync.beforePlay = (id) {
      expect(id, episode.id);
      return check.future;
    };
    try {
      final mini = find.byType(MiniPlayer);
      final original = tester.getRect(mini);
      await app.mini(l.play);
      expect(find.text(l.checkingPosition), findsNothing);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text(l.checkingPosition), findsOneWidget);
      expect(player.isPlaying, isFalse);

      check.complete();
      await tester.pumpAndSettle();
      expect(player.current?.id, episode.id);
      expect(player.position.value, stored);
      expect(player.isPlaying, isTrue);

      await app.mini(l.pause);
      expect(player.isPlaying, isFalse);
      expect(tester.getRect(mini), original);
      await app.mini(episode.title);
      expect(find.byType(PlayerPage), findsOneWidget);
      await app.tapText(
        l.skipForwardValue(app.services.settings.skipForwardSeconds),
      );
      expect(player.position.value, stored + const Duration(seconds: 30));
      expect(tester.takeException(), isNull);
    } finally {
      if (!check.isCompleted) check.complete();
      await app.finish();
    }
  });

  testWidgets(
    'playback clocks sample every second and immediately after a skip',
    (tester) async {
      final app = await _phone(tester);
      final player = app.services.player;
      try {
        await app.mini(app.strings.play);
        await app.mini(app.episode(101));
        expect(find.text('32:00'), findsOneWidget);
        expect(find.text('−23:00'), findsOneWidget);
        await tester.pump(const Duration(seconds: 1));
        expect(find.text('32:01'), findsOneWidget);
        expect(find.text('−22:59'), findsOneWidget);

        await app.tapText(app.strings.skipForwardValue(30));
        expect(player.position.value, const Duration(minutes: 32, seconds: 31));
        expect(find.text('32:31'), findsOneWidget);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('episode-end sleep stops before the next queued episode', (
    tester,
  ) async {
    final app = await _phone(tester);
    final l = app.strings;
    final player = app.services.player;
    try {
      app.services.settings.showSpeedAndSleep = true;
      await app.mini(l.play);
      await app.mini(app.episode(101));
      await app.tapText(l.sleep);
      await app.dialog(l.sleepEndOfEpisode);
      expect(find.text(l.sleepEndValue), findsOneWidget);
      expect(player.sleepAtEndOfEpisode, isTrue);
      expect(player.sleepRemaining, isNull);
      final nextId = app.services.library.queue.first.id;
      app.engine.complete(player.duration!);
      await tester.pumpAndSettle();
      expect(app.services.library.stateOf(101).isPlayed, isTrue);
      expect(player.current, isNull);
      expect(app.services.library.queue.first.id, nextId);
      expect(player.isPlaying, isFalse);
      expect(app.services.settings.autoplayQueue, isTrue);
    } finally {
      await app.finish();
    }
  });

  testWidgets('dismiss asks before losing a position or download', (
    tester,
  ) async {
    final app = await _phone(tester);
    final l = app.strings;
    final library = app.services.library;
    try {
      await app.openEpisode(204);
      await app.tapText(l.dismiss);
      expect(find.text(l.dismissTitle), findsOneWidget);
      expect(find.text(l.dismissPositionAndFile('41:00')), findsOneWidget);
      await tester.tapAt(const Offset(12, 12));
      await tester.pumpAndSettle();
      expect(find.byType(EinkDialogPanel), findsOneWidget);
      await app.dialog(l.cancel);
      expect(library.stateOf(204).positionMs, 2460000);
      expect(app.services.downloads.statusOf(204).status, DownloadStatus.done);

      await tester.pump(const Duration(milliseconds: 601));
      await app.tapText(l.dismiss);
      await app.dialog(l.dismiss);
      expect(library.stateOf(204).isDismissed, isTrue);
      expect(library.stateOf(204).positionMs, 0);
      expect(library.inProgress.any((episode) => episode.id == 204), isFalse);
      expect(app.services.downloads.statusOf(204).status, DownloadStatus.none);
      expect(find.byType(EpisodePage), findsOneWidget);
      expect(find.text(l.markUnplayed), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'dismiss is immediate for untouched episodes and absent for played',
    (tester) async {
      final app = await _phone(tester);
      final l = app.strings;
      final library = app.services.library;
      try {
        await app.section(LibrarySection.newEpisodes);
        await app.openEpisode(201);
        await app.tapText(l.dismiss);
        expect(find.byType(EinkDialogPanel), findsNothing);
        expect(library.stateOf(201).isDismissed, isTrue);
        await tester.pump(const Duration(milliseconds: 601));
        await app.tapText(l.markUnplayed);
        await tester.pump(const Duration(milliseconds: 601));
        await app.tapText(l.markPlayed);
        expect(library.stateOf(201).isPlayed, isTrue);
        expect(find.text(l.dismiss), findsNothing);
        expect(find.text(l.markUnplayed), findsOneWidget);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('the About podcast toggle switches New episodes off', (
    tester,
  ) async {
    final app = await _phone(tester);
    try {
      final row = await _showInNewEpisodesRow(app);
      expect(tester.widget<EinkRow>(row).toggled, isTrue);
      await app.tap(row);
      expect(tester.widget<EinkRow>(row).toggled, isFalse);
      expect(app.services.library.podcast(2)!.showInNewEpisodes, isFalse);
    } finally {
      await app.finish();
    }
  });

  testWidgets('the About podcast toggle is a full-width row under the button', (
    tester,
  ) async {
    final app = await _phone(tester);
    try {
      final row = await _showInNewEpisodesRow(app);
      final page = find.byType(AboutPodcastPage);
      final heading = find.descendant(
        of: page,
        matching: find.text(app.services.library.podcast(2)!.title),
      );
      final button = find.descendant(
        of: page,
        matching: find.byType(EinkButton),
      );
      expect(tester.getSize(row).width, tester.getSize(page).width);
      expect(
        tester.getTopLeft(find.text(app.strings.showInNewEpisodes)).dx,
        tester.getTopLeft(heading).dx,
      );
      expect(
        tester.getRect(row).top,
        greaterThan(tester.getRect(button).bottom),
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets('a failed About podcast toggle keeps its value and says so', (
    tester,
  ) async {
    final library = _OfflineToggleLibrary();
    final app = await _phone(tester, library: library);
    final l = app.strings;
    try {
      final row = await _showInNewEpisodesRow(app);
      await app.tap(row);
      expect(tester.widget<EinkRow>(row).toggled, isFalse);
      library.reply.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<EinkRow>(row).toggled, isTrue);
      final error = find.text(l.actionFailed);
      await app.scrollTo(error, find.byType(AboutPodcastPage));
      await tester.pumpAndSettle();
      expect(error.hitTestable(), findsOneWidget);
      expect(
        tester.getRect(error).top,
        greaterThan(tester.getRect(row).bottom),
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'bulk dismissal counts eligible episodes and preserves the queue',
    (tester) async {
      final app = await _phone(tester);
      final l = app.strings;
      final library = app.services.library;
      final queued = library.queue.map((episode) => episode.id).toList();
      final eligible = library
          .episodesOf(2)
          .where(
            (episode) =>
                library.stateOf(episode.id).isNew &&
                !queued.contains(episode.id),
          );
      final count = eligible.length;
      try {
        await app.section(LibrarySection.newEpisodes);
        await app.openEpisode(201);
        await app.tapText(l.dismissOlder);
        expect(find.text(l.dismissCountTitle(count)), findsOneWidget);
        await app.dialog(l.dismissCount(count));
        expect(library.stateOf(201).isDismissed, isTrue);
        expect(library.stateOf(203).isNew, isTrue);
        expect(library.stateOf(204).isInProgress, isTrue);
        expect(library.stateOf(207).isPlayed, isTrue);
        expect(library.queue.map((episode) => episode.id), queued);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('enqueue flips in place and tapping a queue row opens its page', (
    tester,
  ) async {
    final app = await _phone(tester);
    final l = app.strings;
    final library = app.services.library;
    List<int> ids() => [for (final episode in library.queue) episode.id];
    try {
      await app.section(LibrarySection.newEpisodes);
      await app.openEpisode(201);
      final addedAt = tester.getRect(
        find.widgetWithText(EinkButton, l.addToQueue),
      );
      await app.tapText(l.addToQueue);
      expect(ids(), [203, 401, 602, 201]);
      expect(
        tester.getRect(find.widgetWithText(EinkButton, l.removeFromQueue)),
        addedAt,
      );
      await app.back();
      await app.section(LibrarySection.queue);
      await app.row(l.numberedTitle(4, app.episode(201)));
      expect(find.byType(EpisodePage), findsOneWidget);
      await app.tapText(l.removeFromQueue);
      expect(ids(), [203, 401, 602]);
    } finally {
      await app.finish();
    }
  });

  testWidgets('list switcher closes outside and system Back returns home', (
    tester,
  ) async {
    final app = await _phone(tester);
    final l = app.strings;
    try {
      await app.menu();
      expect(find.widgetWithText(EinkRow, l.queue), findsOneWidget);
      await tester.tapAt(const Offset(180, 650));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(EinkRow, l.queue), findsNothing);
      (app.services.library as DemoLibrary).showWatch();
      for (final section in LibrarySection.values.skip(1)) {
        await app.section(section);
        final title = section.label(tester.element(find.byType(EinkHeader)));
        expect(find.widgetWithText(EinkHeader, title), findsOneWidget);
        await app.back();
        expect(find.widgetWithText(EinkHeader, l.inProgress), findsOneWidget);
      }
      expect(app.services.player.isPlaying, isFalse);
    } finally {
      await app.finish();
    }
  });

  testWidgets('login reports rejection and can succeed with the same fields', (
    tester,
  ) async {
    final app = await _phone(tester, loggedIn: false);
    final l = app.strings;
    try {
      await app.tapText(l.connectServer);
      expect(find.byType(LoginPage), findsOneWidget);
      Iterable<TextField> fields() =>
          tester.widgetList<TextField>(find.byType(TextField));
      expect(fields().first.controller!.text, isEmpty);
      expect(fields().first.decoration!.hintText, 'https://…');
      expect(
        fields().take(3).map((field) => field.textInputAction),
        everyElement(TextInputAction.next),
      );
      expect(fields().last.controller!.text, l.defaultAndroidDevice);
      expect(fields().elementAt(2).obscureText, isTrue);
      await app.login(reject: true);
      expect(find.widgetWithText(EinkError, l.loginRejected), findsOneWidget);
      expect(app.services.sync.isLoggedIn, isFalse);
      await app.login();
      expect(app.services.sync.isLoggedIn, isTrue);
      expect(find.byType(LoginPage), findsNothing);
      expect(find.widgetWithText(EinkHeader, l.inProgress), findsOneWidget);
    } finally {
      await app.finish();
    }
  });
}

void _checkTextLayout(String screen) {
  final labels = find.descendant(
    of: find.byType(Text),
    matching: find.byType(RichText),
  );
  for (final element in labels.evaluate()) {
    final paragraph = element.renderObject! as RenderParagraph;
    final reason = '$screen: ${paragraph.text.toPlainText()}';
    expect(
      paragraph.text.style?.fontSize,
      greaterThanOrEqualTo(16),
      reason: reason,
    );
    expect(
      paragraph.size.height,
      greaterThanOrEqualTo(
        paragraph.getMaxIntrinsicHeight(paragraph.size.width) - 1,
      ),
      reason: reason,
    );
    expect(_fontUnderline(paragraph.text), isFalse, reason: reason);
  }
  for (final underlined in [
    find.byType(DesktopPlayer),
    find.byType(MiniPlayer),
    find.byWidgetPredicate(
      (widget) => widget is PlainLinks && widget.text.contains('://'),
    ),
    find.byWidgetPredicate((widget) => widget is EinkRow && widget.underlined),
  ]) {
    for (final part in underlined.evaluate()) {
      final text = find.descendant(
        of: find.byElementPredicate((element) => element == part),
        matching: find.byType(UnderlinedText),
      );
      expect(text, findsWidgets, reason: '$screen: ${part.widget.runtimeType}');
      expect(
        text.first,
        paints..rect(),
        reason: '$screen: ${part.widget.runtimeType}',
      );
    }
  }
  expect(
    find.descendant(of: find.byType(FittedBox), matching: find.byType(Text)),
    findsNothing,
    reason: screen,
  );
}

// It cuts through the letters; UnderlinedText draws below them.
bool _fontUnderline(InlineSpan span) =>
    span.style?.decoration?.contains(TextDecoration.underline) == true ||
    span is TextSpan && (span.children?.any(_fontUnderline) ?? false);

Future<UiHarness> _phone(
  WidgetTester tester, {
  bool loggedIn = true,
  DemoLibrary? library,
}) => UiHarness.open(
  tester,
  size: const Size(392, 785),
  loggedIn: loggedIn,
  library: library,
);

Future<Finder> _showInNewEpisodesRow(UiHarness app) async {
  await app.section(LibrarySection.podcasts);
  await app.scrollToRow(
    app.services.library.podcast(2)!.title,
    find.byType(PodcastList),
  );
  await app.tap(find.byTooltip(app.strings.aboutPodcast));
  final row = find.widgetWithText(EinkRow, app.strings.showInNewEpisodes);
  await app.scrollTo(row, find.byType(AboutPodcastPage));
  return row;
}

class _OfflineToggleLibrary extends DemoLibrary {
  final reply = Completer<void>();

  @override
  Future<void> setShowInNewEpisodes(int podcastId, bool show) async {
    await reply.future;
    throw OfflineException();
  }
}

class _LongDescriptionLibrary extends DemoLibrary {
  @override
  Future<String> description(int episodeId) async =>
      List.filled(16, await super.description(episodeId)).join('\n\n');
}

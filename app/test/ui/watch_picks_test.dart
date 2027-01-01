import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/ui/desktop_views.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/episode_page.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'fixtures/demo_library.dart';
import 'ui_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String font;
  setUpAll(() async => font = await loadTestFonts());

  final page = find.byType(EpisodePage);
  final dialog = find.byType(EinkDialogPanel);
  final list = find.byType(EpisodeList);
  Finder row(String title) => find.widgetWithText(EinkRow, title);
  Finder button(String label) => find.widgetWithText(EinkButton, label);
  List<String> actions(WidgetTester tester, Finder view) => [
    for (final item in tester.widgetList<EinkButton>(
      find.descendant(of: view, matching: find.byType(EinkButton)),
    ))
      item.label,
  ];

  Future<UiHarness> phone(
    WidgetTester tester, {
    Locale locale = const Locale('cs'),
  }) => UiHarness.open(
    tester,
    library: DemoLibrary()..showWatch(),
    size: palmaSize,
    textScale: palmaTextScale,
    locale: locale,
  );

  testWidgets(
    'the episode menu keeps, removes and adds a watch pick after Download',
    (tester) async {
      final app = await phone(tester);
      final library = app.services.library;
      final l = app.strings;
      try {
        await app.holdRow(app.episode(101));
        expect(
          actions(tester, dialog),
          containsAllInOrder([l.deleteFile, 'Nechat v hodinkách']),
        );
        await app.dialog(l.keepOnWatch);
        expect(library.watch!.picked, [204, 704, 101]);
        await app.holdRow(app.episode(704));
        expect(
          actions(tester, dialog),
          containsAllInOrder([l.download, 'Odebrat z hodinek']),
        );
        await app.dialog(l.removeFromWatch);
        expect(library.watch!.picked, [204, 101]);
        await app.holdRow(app.episode(704));
        expect(
          actions(tester, dialog),
          containsAllInOrder([l.download, 'Stáhnout do hodinek']),
        );
        await app.dialog(l.downloadToWatch);
        expect(library.watch!.picked, [204, 101, 704]);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('a quick second tap cannot undo a pick on the episode page', (
    tester,
  ) async {
    final app = await phone(tester, locale: const Locale('en'));
    final library = app.services.library;
    final l = app.strings;
    try {
      await app.openEpisode(101);
      expect(
        actions(tester, page),
        containsAllInOrder([l.deleteFile, 'Keep on watch']),
      );
      final keep = button(l.keepOnWatch);
      final original = tester.getRect(keep);
      expect(
        tester.widget<EinkButton>(keep).alternatives,
        containsAll([
          'Keep on watch',
          'Remove from watch',
          'Download to watch',
        ]),
      );
      await app.tap(keep);
      expect(tester.getRect(button(l.removeFromWatch)), original);
      await app.tapText(l.removeFromWatch);
      expect(library.watch!.picked, contains(101));
      await tester.pump(doubleTapGuard);
      await app.tapText(l.removeFromWatch);
      expect(library.watch!.picked, isNot(contains(101)));
      expect(button(l.keepOnWatch), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  testWidgets('an online command failure is shown from the menu and the page', (
    tester,
  ) async {
    final app = await phone(tester);
    final library = app.services.library as DemoLibrary;
    final l = app.strings;
    library.beforeWatchPick = (_, _) async => throw OfflineException();
    try {
      await app.holdRow(app.episode(704));
      await app.dialog(l.removeFromWatch);
      expect(
        find.widgetWithText(EinkDialogPanel, l.actionFailed),
        findsOneWidget,
      );
      await app.dialog(l.close);
      await app.openEpisode(704);
      await app.tapText(l.removeFromWatch);
      expect(find.widgetWithText(EinkError, l.actionFailed), findsOneWidget);
      expect(library.watch!.picked, contains(704));
      library.beforeWatchPick = null;
      await tester.pump(doubleTapGuard);
      await app.tapText(l.removeFromWatch);
      expect(find.text(l.actionFailed), findsNothing);
      expect(button(l.downloadToWatch), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  for (final wide in [true, false]) {
    testWidgets(
      'both download and watch markers fit a ${wide ? 'wide' : 'narrow'} phone row and page',
      (tester) async {
        final app = await UiHarness.open(
          tester,
          library: DemoLibrary()
            ..showWatch(const WatchEpisodes(picked: [204], downloaded: [101])),
          size: Size(wide ? 900 : 320, 1080),
          textScale: wide ? 1 : 1.8,
        );
        final l = app.strings;
        void marker(Finder parent, IconData icon, String label) {
          final image = find.descendant(
            of: parent,
            matching: find.byIcon(icon),
          );
          expect(
            tester.widget<Icon>(image).semanticLabel,
            wide ? isNull : label,
          );
          expect(
            find.descendant(of: parent, matching: find.text(label)),
            wide ? findsOneWidget : findsNothing,
          );
        }

        try {
          for (final (id, icon, label) in [
            (101, Icons.watch, 'v hodinkách'),
            (204, Icons.watch_outlined, 'čeká na hodinky'),
          ]) {
            final item = row(app.episode(id));
            marker(item, icon, label);
            marker(item, Icons.download_outlined, l.stateDownloaded);
            await app.openEpisode(id);
            marker(page, icon, label);
            marker(page, Icons.download_outlined, l.stateDownloaded);
            await app.back();
          }
          await app.section(LibrarySection.downloads);
          marker(
            row(app.episode(204)),
            Icons.watch_outlined,
            l.stateWaitingForWatch,
          );
          marker(row(app.episode(101)), Icons.watch, l.stateOnWatch);
        } finally {
          await app.finish();
        }
      },
    );
  }

  testWidgets(
    'finished rows and pages hide stale reports and allow a fresh pick',
    (tester) async {
      final app = await phone(tester);
      final library = app.services.library as DemoLibrary;
      final l = app.strings;
      try {
        await library.markPlayed(101);
        await library.dismiss(102);
        library.showWatch(
          const WatchEpisodes(picked: [101, 102], downloaded: [101]),
        );
        await app.section(LibrarySection.podcasts);
        await app.scrollToRow(
          library.podcast(1)!.title,
          find.byType(PodcastList),
        );
        for (final id in [101, 102]) {
          final item = row(app.episode(id));
          expect(
            find.descendant(of: item, matching: find.byIcon(Icons.watch)),
            findsNothing,
          );
          expect(
            find.descendant(
              of: item,
              matching: find.byIcon(Icons.watch_outlined),
            ),
            findsNothing,
          );
          await app.openEpisode(id);
          expect(find.byIcon(Icons.watch), findsNothing);
          expect(find.byIcon(Icons.watch_outlined), findsNothing);
          await app.tapText(l.downloadToWatch);
          expect(library.stateOf(id).isNew, isTrue);
          expect(button(l.removeFromWatch), findsOneWidget);
          await app.back();
        }
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets(
    'Watch follows Downloads, lists picks first and always spells out the status',
    (tester) async {
      final library = DemoLibrary()
        ..showWatch(
          const WatchEpisodes(
            picked: [204, 303, 704, 999],
            downloaded: [101, 107, 204, 203],
          ),
        );
      final app = await UiHarness.open(
        tester,
        size: const Size(320, 1200),
        library: library,
      );
      final l = app.strings;
      try {
        await app.menu();
        final labels = tester
            .widgetList<EinkRow>(find.byType(EinkRow))
            .map((r) => r.title)
            .toList();
        expect(labels[labels.indexOf(l.downloads) + 1], 'Hodinky');
        await app.row(l.watch);
        final shown = tester.widget<EpisodeList>(list);
        expect(shown.kind, EpisodeListKind.watch);
        expect(shown.episodes.map((e) => e.id), [204, 704, 101, 203]);
        expect(
          find.descendant(
            of: row(app.episode(704)),
            matching: find.text(l.stateWaitingForWatch),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: row(app.episode(204)),
            matching: find.text(l.stateOnWatch),
          ),
          findsOneWidget,
        );
        await library.markPlayed(704);
        await tester.pumpAndSettle();
        expect(row(app.episode(704)), findsNothing);
        library.showWatch(null);
        await tester.pumpAndSettle();
        expect(
          tester.widget<EpisodeList>(list).kind,
          EpisodeListKind.inProgress,
        );
        expect(find.widgetWithText(EinkHeader, l.inProgress), findsOneWidget);
      } finally {
        await app.finish();
      }
    },
  );

  for (final (locale, message) in const [
    (
      Locale('cs'),
      'V hodinkách zatím nemáš žádné díly. U dílu zvol „Stáhnout do hodinek“.',
    ),
    (
      Locale('en'),
      'No episodes on the watch yet. Choose “Download to watch” on an episode.',
    ),
  ]) {
    testWidgets('an empty watch explains how to pick an episode in $locale', (
      tester,
    ) async {
      final app = await phone(tester, locale: locale);
      try {
        (app.services.library as DemoLibrary).showWatch(
          const WatchEpisodes(picked: [], downloaded: []),
        );
        await app.section(LibrarySection.watch);
        expect(find.widgetWithText(PageMessage, message), findsOneWidget);
      } finally {
        await app.finish();
      }
    });
  }

  for (final wide in [true, false]) {
    testWidgets(
      'Linux ${wide ? 'wide' : 'narrow'} menu opens Watch outside the four tabs',
      (tester) async {
        final app = await UiHarness.open(
          tester,
          size: wide ? dasungSize : paperlikeSize,
          locale: const Locale('en'),
          desktopFont: font,
          library: DemoLibrary()..showWatch(),
        );
        final l = app.strings;
        try {
          if (wide) {
            expect(
              tester.widget<DesktopHeader>(find.byType(DesktopHeader)).sections,
              [
                LibrarySection.inProgress,
                LibrarySection.queue,
                LibrarySection.newEpisodes,
                LibrarySection.podcasts,
              ],
            );
            await app.press(LogicalKeyboardKey.f10);
            final item = find.byType(MenuItemButton).first;
            expect(
              find.descendant(of: item, matching: find.text('Watch')),
              findsOneWidget,
            );
            expect(
              find.descendant(
                of: item,
                matching: find.byIcon(Icons.watch_outlined),
              ),
              findsOneWidget,
            );
            await app.tap(item);
            expect(
              tester.getTopRight(list).dx,
              lessThanOrEqualTo(tester.getTopLeft(page).dx),
            );
          } else {
            await app.menu();
            final labels = tester
                .widgetList<EinkRow>(find.byType(EinkRow))
                .map((r) => r.title)
                .toList();
            expect(labels, isNot(contains(l.downloads)));
            expect(labels[labels.indexOf(l.settings) - 1], l.watch);
            await app.row(l.watch);
          }
          expect(tester.widget<EpisodeList>(list).kind, EpisodeListKind.watch);
          await app.press(LogicalKeyboardKey.arrowDown);
          if (!wide) await app.press(LogicalKeyboardKey.enter);
          expect(tester.widget<EpisodePage>(page).episode.id, 204);
          expect(button(l.download), findsNothing);
          expect(button(l.deleteFile), findsNothing);
          expect(button(l.removeFromWatch), findsOneWidget);
          await app.press(LogicalKeyboardKey.pageUp, control: true);
          expect(find.byType(PodcastList), findsOneWidget);
          await app.section(LibrarySection.watch);
          await app.press(LogicalKeyboardKey.pageDown, control: true);
          expect(
            tester.widget<EpisodeList>(list).kind,
            EpisodeListKind.inProgress,
          );
        } finally {
          await app.finish();
        }
      },
    );
  }

  for (final desktop in [false, true]) {
    testWidgets(
      'no watch actions, markers or list without a report on ${desktop ? 'Linux' : 'Android'}',
      (tester) async {
        final app = await UiHarness.open(
          tester,
          size: desktop ? dasungSize : palmaSize,
          desktopFont: desktop ? font : null,
        );
        final l = app.strings;
        void absent() {
          for (final text in [
            l.downloadToWatch,
            l.keepOnWatch,
            l.removeFromWatch,
            l.watch,
            l.stateOnWatch,
            l.stateWaitingForWatch,
          ]) {
            expect(find.text(text), findsNothing);
          }
          expect(find.byIcon(Icons.watch), findsNothing);
          expect(find.byIcon(Icons.watch_outlined), findsNothing);
        }

        try {
          if (desktop) {
            await app.press(LogicalKeyboardKey.f10);
          } else {
            await app.menu();
          }
          absent();
          if (desktop) {
            await app.press(LogicalKeyboardKey.f10);
          } else {
            await app.back();
          }
          await app.holdRow(app.episode(101), rightClick: desktop);
          absent();
          await app.dialog(l.close);
          await app.openEpisode(101);
          absent();
        } finally {
          await app.finish();
        }
      },
    );
  }
}

import 'dart:async';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/core/services.dart';
import 'package:easypodcast/ui/account_pages.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/episode_page.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/podcast_search.dart';
import 'package:easypodcast/ui/podcast_search_field.dart';
import 'package:easypodcast/ui/theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'fixtures/demo_api.dart';
import 'fixtures/demo_library.dart';
import 'fixtures/demo_sync.dart';
import 'ui_test_support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String font;
  setUpAll(() async => font = await loadTestFonts());

  test('title matching folds case and accents and requires every word', () {
    final episodes = [
      for (final (index, title) in [
        'Tomáš na cestě',
        'Tomáš Roud v Brně',
        'Roud vypráví',
        'Rozhovor: Roud a Toma\u0301s\u030c',
      ].indexed)
        Episode(id: index, podcastId: 1, title: title, enclosureUrl: ''),
    ];

    final words = podcastSearchWords('  ROUD\tTOMAS  ');
    final matches = matchPodcastEpisodes(episodes, words, const {2});
    expect(matches.episodes.map((episode) => episode.id), [1, 3, 2]);
    expect(matches.titleMatches, 2);
    expect(podcastSearchWords('Španělské PIÑATA'), ['spanelske', 'pinata']);
  });

  test(
    'global matching keeps 100 title and 100 description matches, undated last',
    () {
      final publishedAt = DateTime.utc(2026, 11, 26);
      final episodes = [
        const Episode(id: 200, podcastId: 1, title: 'Title', enclosureUrl: ''),
        for (var id = 1; id <= 401; id++)
          Episode(
            id: id,
            podcastId: 2,
            title: id <= 101 ? 'Title' : 'Other',
            enclosureUrl: '',
            publishedAt: publishedAt,
          ),
      ];
      final matches = matchLibraryEpisodes(
        episodes,
        podcastSearchWords('title'),
        {for (var id = 301; id <= 401; id++) id},
        {},
      );
      expect(matches.episodes.map((episode) => episode.id), [
        for (var id = 101; id >= 2; id--) id,
        for (var id = 401; id >= 302; id--) id,
      ]);
      expect(matches.titleMatches, 100);
    },
  );

  testWidgets('title search works offline and clear or Back close it', (
    tester,
  ) async {
    final (app, api) = await _openPodcast(tester);
    final l = app.strings;
    final all = _episodeIds(tester);
    final field = find.byType(TextField);
    try {
      (app.services.sync as DemoSyncService).setOffline();
      await tester.pump();
      expect(find.text(l.foundInDescription), findsNothing);
      await app.row(l.searchThisPodcast);
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText))
            .focusNode
            .hasFocus,
        isTrue,
      );
      expect(
        tester.widget<TextField>(field).decoration!.hintText,
        l.searchThisPodcastHint,
      );
      await tester.enterText(field, '  NADRAZI nocni ');
      await tester.pump();
      expect(_episodeIds(tester), [102, 108, 114, 120]);
      await tester.pump(const Duration(milliseconds: 401));
      api.requests.single.$3.completeError(OfflineException());
      await tester.pump();
      expect(_episodeIds(tester), [102, 108, 114, 120]);
      await _expectBelowResults(app, l.descriptionSearchFailed, (found) {
        expect(
          find.ancestor(of: found, matching: find.byType(EinkError)),
          findsOneWidget,
        );
      });
      await tester.enterText(field, 'n');
      await tester.pump();
      expect(
        tester.widget<EpisodeList>(find.byType(EpisodeList)).status,
        isNull,
      );

      await app.tap(find.byTooltip(l.clearSearch));
      expect(field, findsNothing);
      expect(_episodeIds(tester), all);
      await app.row(l.searchThisPodcast);
      await tester.enterText(field, 'no such episode');
      await tester.pump();
      expect(_episodeIds(tester), isEmpty);
      expect(find.text(l.searchingDescriptions), findsOneWidget);
      expect(find.text(l.noMatchingEpisodes), findsNothing);
      await tester.pump(const Duration(milliseconds: 400));
      api.requests.last.$3.complete(const []);
      await tester.pump();
      final empty = find.text(l.noMatchingEpisodes);
      if (empty.hitTestable().evaluate().isEmpty) {
        await app.scrollTo(empty, find.byType(EpisodeList));
      }
      expect(empty.hitTestable(), findsOneWidget);

      await app.back();
      expect(field, findsNothing);
      expect(find.widgetWithText(EinkRow, l.searchThisPodcast), findsOneWidget);
      expect(_episodeIds(tester), all);
    } finally {
      await app.finish();
    }
  });

  testWidgets('the search field shows a steady cursor', (tester) async {
    final (app, _) = await _openPodcast(tester);
    try {
      await app.row(app.strings.searchThisPodcast);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).showCursor,
        isTrue,
      );
      expect(EditableText.debugDeterministicCursor, isTrue);
    } finally {
      await app.finish();
    }
  });

  testWidgets('screen readers hear the search field name once', (tester) async {
    final (app, _) = await _openPodcast(tester);
    final semantics = tester.ensureSemantics();
    final name = find.bySemanticsLabel(app.strings.searchThisPodcastHint);
    try {
      await app.row(app.strings.searchThisPodcast);
      expect(name, findsOneWidget);
      await tester.enterText(find.byType(TextField), 'vlak');
      await tester.pump();
      expect(
        tester.getSemantics(name),
        isSemantics(isTextField: true, value: 'vlak'),
      );
    } finally {
      semantics.dispose();
      await app.finish();
    }
  });

  testWidgets('debounces server search and appends matches in list order', (
    tester,
  ) async {
    final (app, api) = await _openPodcast(tester);
    final field = find.byType(TextField);
    try {
      await app.row(app.strings.searchThisPodcast);
      await tester.enterText(field, 'vlak');
      await tester.pump(const Duration(milliseconds: 300));
      expect(_episodeIds(tester), [101, 107, 113, 119]);
      expect(api.requests, isEmpty);

      await tester.enterText(field, 'noční nádraží');
      await tester.pump(const Duration(milliseconds: 399));
      expect(_episodeIds(tester), [102, 108, 114, 120]);
      expect(api.requests, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(api.requests.single.$1, 1);
      expect(api.requests.single.$2, 'noční nádraží');
      api.requests.single.$3.complete([115, 108, 103, 115, 999]);
      await tester.pumpAndSettle();
      expect(_episodeIds(tester), [102, 108, 114, 120, 103, 115]);
      await _expectDescriptionHeadingAbove(app, app.episode(103));
    } finally {
      await app.finish();
    }
  });

  testWidgets('stale results and failed searches leave the local matches', (
    tester,
  ) async {
    final (app, api) = await _openPodcast(tester);
    final field = find.byType(TextField);
    try {
      await app.row(app.strings.searchThisPodcast);
      await tester.enterText(field, 'noční nádraží');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(field, 'vlak');
      api.requests.single.$3.complete([103]);
      await tester.pump();
      expect(_episodeIds(tester), [101, 107, 113, 119]);

      await tester.pump(const Duration(milliseconds: 400));
      api.requests.last.$3.completeError(OfflineException());
      await tester.pump();
      expect(_episodeIds(tester), [101, 107, 113, 119]);
      expect(find.text(app.strings.foundInDescription), findsNothing);
      await _expectBelowResults(app, app.strings.descriptionSearchFailed);

      await tester.enterText(field, 'nocni');
      await tester.pump(const Duration(milliseconds: 400));
      api.requests.last.$3.completeError(StateError('malformed answer'));
      await tester.pump();
      expect(_episodeIds(tester), [102, 108, 114, 120]);
      await _expectBelowResults(app, app.strings.descriptionSearchFailed);
      await app.tap(find.byTooltip(app.strings.clearSearch));
      await app.row(app.strings.searchThisPodcast);
      expect(
        tester.widget<EpisodeList>(find.byType(EpisodeList)).status,
        isNull,
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets('podcast search filters an empty query and resets on close', (
    tester,
  ) async {
    final (app, api) = await _openPodcast(tester);
    final library = app.services.library;
    final l = app.strings;
    final all = _episodeIds(tester);
    final field = find.byType(TextField);
    final unplayed = _filterButton(l.searchFilterUnplayed);
    try {
      await library.dismiss(103);
      await app.row(l.searchThisPodcast);
      expect(
        tester.widget<EinkButton>(_filterButton(l.searchFilterAll)).selected,
        isTrue,
      );
      await app.tap(unplayed);
      final unplayedIds = all.where((id) => id != 107 && id != 108);
      expect(_episodeIds(tester), unplayedIds);

      await app.openEpisode(101);
      await app.back();
      expect(tester.widget<EinkButton>(unplayed).selected, isTrue);
      expect(_episodeIds(tester), unplayedIds);

      await library.markNew(107);
      await library.markNew(108);
      await app.tap(_filterButton(l.searchFilterPlayed));
      expect(_episodeIds(tester), isEmpty);
      expect(find.text(l.noMatchingEpisodes), findsOneWidget);
      expect(find.text(l.podcastEmpty), findsNothing);
      await tester.pump(const Duration(milliseconds: 400));
      expect(api.requests, isEmpty);

      await tester.enterText(field, 'v');
      await app.tap(find.byTooltip(l.clearSearch));
      expect(_episodeIds(tester), all);
      await app.row(l.searchThisPodcast);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      expect(
        tester.widget<EinkButton>(_filterButton(l.searchFilterAll)).selected,
        isTrue,
      );
      expect(_episodeIds(tester), all);
    } finally {
      await app.finish();
    }
  });

  testWidgets('changing the podcast filter ignores older description replies', (
    tester,
  ) async {
    final (app, api) = await _openPodcast(tester);
    final l = app.strings;
    final field = find.byType(TextField);
    try {
      await app.services.library.dismiss(103);
      await app.row(l.searchThisPodcast);
      await tester.enterText(field, '  vlak  ');
      await tester.pump(const Duration(milliseconds: 400));
      expect(_episodeIds(tester), [101, 107, 113, 119]);
      final original = api.requests.single;
      expect(original.played, isNull);

      await app.tap(_filterButton(l.searchFilterPlayed));
      expect(_episodeIds(tester), [107]);
      expect(find.text(l.searchingDescriptions), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 400));
      final played = api.requests.last;
      expect(api.requests, hasLength(2));
      expect(played.played, isTrue);
      expect(played.$2, 'vlak');
      original.$3.complete([108]);
      await tester.pumpAndSettle();
      expect(_episodeIds(tester), [107]);
      expect(find.text(l.searchingDescriptions), findsOneWidget);

      played.$3.complete([108, 103]);
      await tester.pumpAndSettle();
      expect(_episodeIds(tester), [107, 108]);
      await app.tap(_filterButton(l.searchFilterUnplayed));
      expect(_episodeIds(tester), [101, 113, 119]);
      await tester.pump(const Duration(milliseconds: 400));
      final unplayed = api.requests.last;
      expect(unplayed.played, isFalse);
      expect(unplayed.$2, 'vlak');
      unplayed.$3.complete([108, 103]);
      await tester.pumpAndSettle();
      expect(_episodeIds(tester), [101, 113, 119, 103]);
    } finally {
      await app.finish();
    }
  });

  testWidgets('Escape in the search field closes only the search on Linux', (
    tester,
  ) async {
    final (app, _) = await _openPodcast(tester, desktopFont: font);
    final field = find.byType(TextField);
    try {
      await app.row(app.strings.searchThisPodcast);
      await tester.enterText(field, 'vlak');
      await tester.pump();
      final episode = app.services.library
          .episodesOf(1)
          .firstWhere((episode) => episode.id == 101);
      await app.tap(find.byKey(EpisodeRowKey(episode)));
      expect(find.byType(EpisodePage), findsOneWidget);
      await app.tap(field);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(field, findsNothing);
      expect(
        tester.widget<EpisodePage>(find.byType(EpisodePage)).episode.id,
        101,
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'global search matches subscribed podcast and episode titles offline',
    (tester) async {
      final (app, api) = await _openHarness(tester);
      final field = find.byType(TextField);
      try {
        await app.services.library.unsubscribe(4);
        (app.services.sync as DemoSyncService).setOffline();
        await app.section(LibrarySection.search);
        expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
        await tester.enterText(field, '  POSLEDNI  ');
        await tester.pump();
        expect(
          _titledRow(app.services.library.podcast(1)!.title),
          findsOneWidget,
        );
        expect(_episodeIds(tester).take(3), [101, 203, 107]);
        expect(
          _episodeIds(tester)
              .every((id) => app.services.library.episode(id)!.podcastId != 4),
          isTrue,
        );
        expect(api.globalRequests, isEmpty);
        final first = _titledRow(app.episode(101));
        final top = tester.getTopLeft(first).dy;
        await tester.pump(const Duration(milliseconds: 400));
        api.globalRequests.single.$2.completeError(OfflineException());
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(first).dy, top);
        expect(_episodeIds(tester).take(3), [101, 203, 107]);
        await _expectBelowResults(app, app.strings.descriptionSearchFailed);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets(
    'global description matches join titles and both result types return to search',
    (tester) async {
      final (app, api) = await _openHarness(tester);
      final field = find.byType(TextField);
      const query = 'posledni';
      try {
        await app.section(LibrarySection.search);
        await tester.enterText(field, 'no such episode');
        await tester.pump(const Duration(milliseconds: 400));
        expect(_episodeIds(tester), isEmpty);
        expect(find.text(app.strings.searchingDescriptions), findsOneWidget);
        api.globalRequests.single.$2.complete(const []);
        await tester.pump();
        expect(find.text(app.strings.noMatchingEpisodes), findsOneWidget);

        await tester.enterText(field, query);
        await tester.pump(const Duration(milliseconds: 399));
        expect(api.globalRequests, hasLength(1));
        expect(_episodeIds(tester).take(3), [101, 203, 406]);
        await tester.pump(const Duration(milliseconds: 1));
        expect(api.globalRequests.last.$1, query);
        api.globalRequests.last.$2.complete([104, 101, 201, 104, 9999]);
        await tester.pumpAndSettle();
        final matched = _episodeIds(tester);
        expect(matched.take(3), [101, 203, 406]);
        expect(matched.skipWhile((id) => id != 201), [201, 104]);
        expect(find.text(app.strings.searchingDescriptions), findsNothing);
        await _expectDescriptionHeadingAbove(app, app.episode(201));

        final title = app.services.library.podcast(1)!.title;
        await app.tap(_titledRow(title));
        expect(
          tester.widget<EpisodeList>(find.byType(EpisodeList)).kind,
          EpisodeListKind.podcast,
        );
        await app.back();
        expect(tester.widget<TextField>(field).controller!.text, query);
        expect(_episodeIds(tester), matched);
        await app.tap(
          _titledRow(app.episode(201)),
          within: find.byType(EpisodeList),
        );
        expect(
          tester.widget<EpisodePage>(find.byType(EpisodePage)).episode.id,
          201,
        );
        await app.back();
        expect(tester.widget<TextField>(field).controller!.text, query);
        expect(_episodeIds(tester), matched);
        expect(api.globalRequests, hasLength(2));
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets(
    'global search filters titles before the cap and still searches descriptions',
    (tester) async {
      final (app, api) = await _openHarness(tester);
      final library = app.services.library;
      const query = 'díl';
      final untitled = library
          .episodesOf(1)
          .firstWhere(
            (episode) =>
                !podcastTitleMatches(episode.title, podcastSearchWords(query)),
          );
      final oldPlayed = library.episodesOf(7).last;
      try {
        await library.markPlayed(oldPlayed.id);
        await app.section(LibrarySection.search);
        await tester.enterText(find.byType(TextField), query);
        await tester.pump(const Duration(milliseconds: 400));
        final titled = _episodeIds(tester);
        expect(titled, hasLength(100));
        expect(titled, isNot(contains(oldPlayed.id)));
        api.globalRequests.single.$2.complete([untitled.id]);
        await tester.pumpAndSettle();
        expect(_episodeIds(tester), [...titled, untitled.id]);

        await app.tap(_filterButton(app.strings.searchFilterPlayed));
        expect(_episodeIds(tester), contains(oldPlayed.id));
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('global search filters episodes and keeps its own choice', (
    tester,
  ) async {
    final (app, api) = await _openHarness(tester);
    final l = app.strings;
    final field = find.byType(TextField);
    const query = 'posledni';
    final podcast = app.services.library.podcast(1)!;
    final all = _filterButton(l.searchFilterAll);
    final played = _filterButton(l.searchFilterPlayed);
    final unplayed = _filterButton(l.searchFilterUnplayed);
    try {
      await app.section(LibrarySection.search);
      expect(tester.widget<EinkButton>(all).selected, isTrue);
      await app.tap(unplayed);
      expect(find.text(l.searchScope), findsOneWidget);
      expect(_titledRow(l.searchApplePodcasts), findsOneWidget);
      expect(find.byType(EpisodeList), findsNothing);
      await tester.pump(const Duration(milliseconds: 400));
      expect(api.globalRequests, isEmpty);

      await tester.enterText(field, query);
      await tester.pump(const Duration(milliseconds: 400));
      expect(_titledRow(podcast.title), findsOneWidget);
      expect(_episodeIds(tester), containsAll([101, 203]));
      expect(_episodeIds(tester), isNot(contains(107)));
      final unplayedRequest = api.globalRequests.single;
      expect(unplayedRequest.played, isFalse);
      unplayedRequest.$2.complete([108, 303]);
      await tester.pumpAndSettle();
      expect(_episodeIds(tester), contains(303));
      expect(_episodeIds(tester), isNot(contains(108)));

      await app.tap(played);
      expect(_titledRow(podcast.title), findsOneWidget);
      expect(_episodeIds(tester), contains(107));
      expect(_episodeIds(tester), isNot(contains(101)));
      await tester.pump(const Duration(milliseconds: 400));
      final playedRequest = api.globalRequests.last;
      expect(playedRequest.played, isTrue);
      expect(playedRequest.$1, query);
      playedRequest.$2.complete([108, 303]);
      await tester.pumpAndSettle();
      final results = _episodeIds(tester);
      expect(results, contains(108));
      expect(results, isNot(contains(303)));

      await app.tap(
        _titledRow(app.episode(107)),
        within: find.byType(EpisodeList),
      );
      await app.back();
      expect(tester.widget<EinkButton>(played).selected, isTrue);
      expect(tester.widget<TextField>(field).controller!.text, query);
      expect(_episodeIds(tester), results);

      await app.tap(_titledRow(podcast.title));
      await app.row(l.searchThisPodcast);
      expect(tester.widget<EinkButton>(all).selected, isTrue);
      await app.tap(unplayed);
      await app.back();
      await app.back();
      expect(tester.widget<EinkButton>(played).selected, isTrue);

      await app.tap(find.byTooltip(l.clearSearch));
      await app.section(LibrarySection.search);
      expect(tester.widget<EinkButton>(all).selected, isTrue);
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'editing a scrolled global search shows the newest results first',
    (tester) async {
      final (app, _) = await _openHarness(tester);
      final field = find.byType(TextField);
      final results = find.descendant(
        of: find.byType(EpisodeList),
        matching: find.byType(Scrollable),
      );
      double offset() => tester.state<ScrollableState>(results).position.pixels;
      try {
        await app.section(LibrarySection.search);
        await tester.enterText(field, 'a');
        await tester.pump();
        await tester.drag(results, const Offset(0, -550));
        await tester.pumpAndSettle();
        expect(offset(), greaterThan(0));

        await tester.enterText(field, 'e');
        await tester.pump();
        expect(offset(), 0);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets(
    'global search explains what it searches and hands the text to Apple Podcasts',
    (tester) async {
      final (app, api) = await _openHarness(tester);
      final l = app.strings;
      final field = find.byType(TextField);
      final apple = find.widgetWithText(EinkRow, l.searchApplePodcasts);
      try {
        await app.section(LibrarySection.search);
        expect(find.text(l.searchScope), findsOneWidget);
        await app.tap(apple);
        expect(find.byType(AddPodcastPage), findsOneWidget);
        expect(api.directoryQueries, isEmpty);
        await app.back();

        await tester.enterText(field, '  Papírová letadla ');
        await tester.pump(const Duration(milliseconds: 400));
        api.globalRequests.single.$2.complete(const []);
        await tester.pumpAndSettle();
        expect(find.text(l.searchScope), findsNothing);
        expect(find.text(l.noMatchingEpisodes), findsOneWidget);
        await tester.tap(apple);
        await tester.pump();
        expect(find.widgetWithText(EinkButton, l.searching), findsOneWidget);
        await tester.pumpAndSettle();
        expect(find.byType(AddPodcastPage), findsOneWidget);
        expect(api.directoryQueries, ['Papírová letadla']);
        expect(
          tester.widget<TextField>(field.first).controller!.text,
          'Papírová letadla',
        );
        expect(_titledRow('Papírová letadla'), findsOneWidget);

        await app.back();
        expect(find.byType(AddPodcastPage), findsNothing);
        expect(
          tester.widget<TextField>(field).controller!.text,
          '  Papírová letadla ',
        );
        await app.back();
        await app.section(LibrarySection.podcasts);
        await app.row(l.addPodcast);
        expect(tester.widget<TextField>(field.first).controller!.text, isEmpty);
        expect(api.directoryQueries, hasLength(1));
      } finally {
        await app.finish();
      }
    },
  );

  for (final (phone, size, textScale) in const [
    ('HiBreak', Size(392, 785), 1.8),
    ('Palma', Size(440, 879), 1.3),
  ]) {
    testWidgets('search filter buttons fit both search fields on $phone', (
      tester,
    ) async {
      final (app, _) = await _openHarness(
        tester,
        size: size,
        textScale: textScale,
      );
      final l = app.strings;
      void checkLayout() {
        expect(tester.takeException(), isNull);
        final fieldBounds = tester.getRect(find.byType(TextField));
        for (final (label, selected) in [
          ('Vše', true),
          ('Přehrané', false),
          ('Nepřehrané', false),
        ]) {
          final choice = _filterButton(label);
          expect(choice.hitTestable(), findsOneWidget);
          final bounds = tester.getRect(choice);
          expect(bounds.top, greaterThanOrEqualTo(fieldBounds.bottom));
          expect(bounds.left, greaterThanOrEqualTo(fieldBounds.left));
          expect(bounds.right, lessThanOrEqualTo(fieldBounds.right));
          expect(bounds.height, greaterThanOrEqualTo(48));
          final style = tester
              .widget<OutlinedButton>(
                find.descendant(
                  of: choice,
                  matching: find.byType(OutlinedButton),
                ),
              )
              .style!;
          expect(
            style.textStyle!.resolve({})!.fontSize,
            buttonLabelStyle.fontSize,
          );
          expect(
            style.backgroundColor!.resolve({}),
            selected ? Colors.black : Colors.white,
          );
        }
        if (phone == 'HiBreak') {
          expect(
            tester.getTopLeft(_filterButton(l.searchFilterUnplayed)).dy,
            greaterThan(tester.getTopLeft(_filterButton(l.searchFilterAll)).dy),
          );
        }
      }

      try {
        await app.section(LibrarySection.search);
        checkLayout();
        await app.back();
        await app.section(LibrarySection.podcasts);
        await app.scrollToRow(
          app.services.library.podcast(1)!.title,
          find.byType(PodcastList),
        );
        await app.row(l.searchThisPodcast);
        checkLayout();
      } finally {
        await app.finish();
      }
    });

    testWidgets('an empty answer leaves the Apple Podcasts row in place on '
        '$phone', (tester) async {
      final (app, api) = await _openHarness(
        tester,
        size: size,
        textScale: textScale,
      );
      final apple = find.widgetWithText(
        EinkRow,
        app.strings.searchApplePodcasts,
      );
      try {
        await app.section(LibrarySection.search);
        await tester.enterText(find.byType(TextField), 'lex fridman');
        await tester.pump();
        final top = tester.getTopLeft(apple).dy;
        await tester.pump(const Duration(milliseconds: 400));
        api.globalRequests.single.$2.complete(const []);
        await tester.pumpAndSettle();
        expect(find.text(app.strings.noMatchingEpisodes), findsOneWidget);
        expect(tester.getTopLeft(apple).dy, top);
      } finally {
        await app.finish();
      }
    });
  }

  for (final global in [false, true]) {
    final scope = global ? 'global search' : 'podcast search';
    testWidgets('Linux keys follow the played filter in $scope', (
      tester,
    ) async {
      final (app, api) = global
          ? await _openHarness(tester, desktopFont: font)
          : await _openPodcast(tester, desktopFont: font);
      final l = app.strings;
      try {
        if (global) {
          await app.section(LibrarySection.search);
          await tester.enterText(find.byType(TextField), 'vlak');
          await tester.pump();
        } else {
          await app.row(l.searchThisPodcast);
        }
        await app.tap(_filterButton(l.searchFilterPlayed));
        if (global) {
          await tester.pump(const Duration(milliseconds: 400));
          api.globalRequests.single.$2.complete([108]);
          await tester.pumpAndSettle();
        }
        expect(_episodeIds(tester), [107, 108]);
        tester.widget<TextField>(find.byType(TextField)).focusNode!.unfocus();
        await tester.pump();
        for (final (key, id) in [
          (LogicalKeyboardKey.arrowDown, 107),
          (LogicalKeyboardKey.arrowDown, 108),
          (LogicalKeyboardKey.arrowUp, 107),
        ]) {
          await tester.sendKeyEvent(key);
          await tester.pumpAndSettle();
          expect(find.byType(EpisodePage), findsOneWidget, reason: '$key');
          expect(
            tester.widget<EpisodePage>(find.byType(EpisodePage)).episode.id,
            id,
          );
        }
      } finally {
        await app.finish();
      }
    });
  }

  testWidgets('a new query replaces the Apple Podcasts search on Linux', (
    tester,
  ) async {
    final (app, api) = await _openHarness(tester, desktopFont: font);
    final l = app.strings;
    final apple = find.widgetWithText(EinkRow, l.searchApplePodcasts);
    final search = find.descendant(
      of: find.byType(PodcastSearchField),
      matching: find.byType(TextField),
    );
    try {
      await app.section(LibrarySection.search);
      await tester.enterText(search, 'vlak');
      await tester.pump();
      await app.tap(apple, within: find.byType(EpisodeList));
      await tester.enterText(search, 'noční vlak');
      await tester.pump();
      await app.tap(apple, within: find.byType(EpisodeList));
      expect(find.byType(AddPodcastPage), findsOneWidget);
      expect(api.directoryQueries, ['vlak', 'noční vlak']);
      await app.back();
      expect(find.byType(AddPodcastPage), findsNothing);
      expect(tester.widget<TextField>(search).controller!.text, 'noční vlak');
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'Escape closes global search and restores the previous list on Linux',
    (tester) async {
      final (app, api) = await _openHarness(tester, desktopFont: font);
      final field = find.byType(TextField);
      try {
        await app.section(LibrarySection.podcasts);
        await app.section(LibrarySection.search);
        expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
        await tester.enterText(field, 'posledni');
        await tester.pump(const Duration(milliseconds: 400));
        api.globalRequests.single.$2.complete(const []);
        await tester.pumpAndSettle();
        await app.tap(
          _titledRow(app.episode(101)),
          within: find.byType(EpisodeList),
        );
        expect(find.byType(EpisodePage), findsOneWidget);
        await app.back();
        expect(find.byType(EpisodePage), findsNothing);
        expect(tester.widget<TextField>(field).controller!.text, 'posledni');
        await app.tap(field);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(field, findsNothing);
        expect(find.byType(PodcastList), findsOneWidget);
      } finally {
        await app.finish();
      }
    },
  );
}

Future<(UiHarness, _SearchApi)> _openPodcast(
  WidgetTester tester, {
  String? desktopFont,
}) async {
  final (app, api) = await _openHarness(tester, desktopFont: desktopFont);
  await app.section(LibrarySection.podcasts);
  await app.scrollToRow(
    app.services.library.podcast(1)!.title,
    find.byType(PodcastList),
  );
  return (app, api);
}

Future<(UiHarness, _SearchApi)> _openHarness(
  WidgetTester tester, {
  String? desktopFont,
  Size? size,
  double textScale = 1.8,
}) async {
  late _SearchApi api;
  final app = await UiHarness.open(
    tester,
    size:
        size ??
        (desktopFont == null ? const Size(360, 720) : const Size(1000, 700)),
    textScale: textScale,
    desktopFont: desktopFont,
    configure: (demo) => AppServices(
      settings: demo.settings,
      library: demo.library,
      sync: demo.sync,
      player: demo.player,
      downloads: demo.downloads,
      api: api = _SearchApi(demo.library as DemoLibrary),
    ),
  );
  return (app, api);
}

Finder _titledRow(String title) => find.byWidgetPredicate(
  (widget) => widget is EinkRow && widget.title == title,
);

Finder _filterButton(String label) => find.descendant(
  of: find.byType(PodcastSearchField),
  matching: find.widgetWithText(EinkButton, label),
);

Future<void> _expectDescriptionHeadingAbove(UiHarness app, String title) =>
    _expectBelowResults(app, app.strings.foundInDescription, (heading) {
      expect(
        find.descendant(
          of: find.ancestor(of: heading, matching: find.byType(Column)).first,
          matching: _titledRow(title),
        ),
        findsOneWidget,
      );
    });

Future<void> _expectBelowResults(
  UiHarness app,
  String text, [
  void Function(Finder found)? check,
]) async {
  final found = find.text(text);
  final list = find.byType(EpisodeList);
  await app.scrollTo(found, list);
  expect(found, findsOneWidget);
  check?.call(found);
  app.tester
      .state<ScrollableState>(
        find.descendant(of: list, matching: find.byType(Scrollable)).first,
      )
      .position
      .jumpTo(0);
  await app.tester.pumpAndSettle();
}

List<int> _episodeIds(WidgetTester tester) => [
  for (final episode
      in tester.widget<EpisodeList>(find.byType(EpisodeList)).episodes)
    episode.id,
];

class _SearchApi extends DemoApiClient {
  _SearchApi(super.library);

  final requests = <(int, String, Completer<List<int>>, {bool? played})>[];
  final globalRequests = <(String, Completer<List<int>>, {bool? played})>[];
  final directoryQueries = <String>[];

  @override
  Future<List<DirectoryPodcast>> searchDirectory(
    String query, {
    Duration? timeout,
  }) {
    directoryQueries.add(query);
    return super.searchDirectory(query, timeout: timeout);
  }

  @override
  Future<List<int>> searchPodcast(
    int podcastId,
    String query, {
    bool? played,
    Duration? timeout,
  }) {
    final result = Completer<List<int>>();
    requests.add((podcastId, query, result, played: played));
    return result.future;
  }

  @override
  Future<List<int>> searchAll(String query, {bool? played, Duration? timeout}) {
    final result = Completer<List<int>>();
    globalRequests.add((query, result, played: played));
    return result.future;
  }
}

import 'dart:async';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/ui/account_pages.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/plain_links.dart';
import 'package:easypodcast/ui/player_views.dart';
import 'package:easypodcast/ui/podcast_preview.dart';
import 'package:easypodcast/ui/theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'fixtures/demo_api.dart';
import 'fixtures/demo_library.dart';
import 'fixtures/demo_sync.dart';
import 'ui_test_support.dart';

const DirectoryPodcast _railway = (
  feedUrl: 'https://railway.example/feed.xml',
  title: 'Noční vlak',
  author: 'Jana Hlaváčková',
  imageUrl: 'https://podcast.example/1/cover.png',
  subscribed: false,
);

const DirectoryPodcast _planes = (
  feedUrl: 'https://planes.example/feed.xml',
  title: 'Papírová letadla',
  author: '',
  imageUrl: null,
  subscribed: false,
);

const _empty = PodcastPreview(
  description: '',
  link: null,
  episodeCount: 0,
  episodes: [],
);
final _page = find.byType(AddPodcastPage);
final _preview = find.byType(PodcastPreviewPage);
final _fields = find.descendant(of: _page, matching: find.byType(TextField));

Finder _button(String label) => find.descendant(
  of: _page,
  matching: find.widgetWithText(EinkButton, label),
);

Finder _rowText(DirectoryPodcast result, String label) => find.descendant(
  of: find.widgetWithText(EinkRow, result.title),
  matching: find.text(label),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String font;
  setUpAll(() async => font = await loadTestFonts());

  testWidgets(
    'only a valid explicit submit searches and waiting blocks repeats',
    (tester) async {
      final (app, api, _) = await _open(tester);
      final l = app.strings;
      try {
        final searchSize = tester.getSize(_button(l.search));
        await tester.enterText(_fields.first, '  a ');
        await tester.pump(const Duration(seconds: 1));
        expect(api.searches, isEmpty);
        await app.tap(_button(l.search));
        expect(tester.testTextInput.isVisible, isTrue);
        expect(
          find.widgetWithText(EinkError, l.directoryTooShort),
          findsOneWidget,
        );
        expect(api.searches, isEmpty);

        await tester.enterText(_fields.first, '  noční vlak  ');
        expect(
          tester.widget<TextField>(_fields.first).textInputAction,
          TextInputAction.search,
        );
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pumpAndSettle();
        expect(api.searches.single.query, 'noční vlak');
        expect(tester.widget<TextField>(_fields.first).enabled, isFalse);
        expect(tester.getSize(_button(l.searching)), searchSize);
        expect(
          find.byWidgetPredicate((widget) => widget is ProgressIndicator),
          findsNothing,
        );
        expect(find.text(l.directoryTooShort), findsNothing);
        await app.tap(_button(l.searching));
        expect(api.searches, hasLength(1));

        api.searches.single.response.complete([_railway]);
        await tester.pumpAndSettle();
        expect(find.text(_railway.title), findsOneWidget);
        expect(find.text(l.directoryEmpty), findsNothing);
        await tester.enterText(_fields.first, '  papír  ');
        await app.tap(_button(l.search));
        expect(tester.testTextInput.isVisible, isFalse);
        expect(api.searches.map((call) => call.query), ['noční vlak', 'papír']);
        expect(find.text(_railway.title), findsNothing);
        api.searches.last.response.complete(const []);
        await tester.pumpAndSettle();
        expect(find.text(l.directoryEmpty), findsOneWidget);
        expect(find.byType(EinkError), findsNothing);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('search errors are shown by type and status and can be retried', (
    tester,
  ) async {
    final (app, api, _) = await _open(tester);
    final l = app.strings;
    try {
      await tester.enterText(_fields.first, 'noční vlak');
      for (final (error, label) in [
        (OfflineException(), l.directoryOffline),
        (ApiException(404, 'not found'), l.directoryOff),
        (ApiException(502, '<html>Bad gateway</html>'), l.directoryFailed),
        (TypeError(), l.directoryFailed),
      ]) {
        await app.tap(_button(l.search));
        expect(find.byType(EinkError), findsNothing);
        api.searches.last.response.completeError(error);
        await tester.pumpAndSettle();
        expect(find.widgetWithText(EinkError, label), findsOneWidget);
        expect(find.text(l.directoryEmpty), findsNothing);
      }
      expect(api.searches, hasLength(4));
    } finally {
      await app.finish();
    }
  });

  for (final fromDirectory in [true, false]) {
    testWidgets(
      'local subscription errors and retry by ${fromDirectory ? 'search' : 'address'}',
      (tester) async {
        final (app, api, library) = await _open(tester);
        final l = app.strings;
        try {
          await app.services.sync.useWithoutServer();
          if (fromDirectory) {
            await tester.enterText(_fields.first, 'vlak');
            await app.tap(_button(l.search));
            api.searches.single.response.completeError(OfflineException());
            await tester.pumpAndSettle();
            expect(find.text(l.directoryNoNetwork), findsOneWidget);
            await app.tap(_button(l.search));
            api.searches.last.response.complete([_railway]);
            await tester.pumpAndSettle();
            await app.row(_railway.title);
            await tester.pump(doubleTapGuard);
          } else {
            await tester.enterText(_fields.last, _railway.feedUrl);
          }
          Future<void> add() async {
            await app.tap(_button(l.addPodcast), within: _page);
            expect(library.adds.last.feedUrl, _railway.feedUrl);
          }

          for (final (error, message) in [
            (OfflineException(), l.feedUnreachable),
            (
              ApiException(422, 'unusable'),
              fromDirectory ? l.feedUnavailable : l.invalidFeed,
            ),
          ]) {
            await add();
            library.adds.last.response.completeError(error);
            await tester.pumpAndSettle();
            expect(find.widgetWithText(EinkError, message), findsOneWidget);
            await tester.pump(doubleTapGuard);
          }
          await add();
          library.adds.last.response.complete();
          await tester.pumpAndSettle();
          expect(_page, findsNothing);
          expect(
            find.widgetWithText(EinkHeader, 'railway.example'),
            findsWidgets,
          );
        } finally {
          await app.finish();
        }
      },
    );
  }

  testWidgets('rows have no plus and only subscriptions have a bold mark', (
    tester,
  ) async {
    final (app, api, library) = await _open(tester);
    final l = app.strings;
    final results = await DemoApiClient(library).searchDirectory('vlak');
    try {
      await _showResults(app, api, results);
      for (final result in results.take(2)) {
        final row = find.widgetWithText(EinkRow, result.title);
        expect(row, findsOneWidget);
        expect(_rowText(result, result.author), findsOneWidget);
        final mark = _rowText(result, l.subscribedMark);
        final plus = find.descendant(of: row, matching: find.byIcon(Icons.add));
        expect(plus, findsNothing);
        if (result.subscribed) {
          expect(mark, findsOneWidget);
          expect(tester.widget<Text>(mark).style?.fontWeight, FontWeight.w700);
        } else {
          expect(mark, findsNothing);
        }
        final thumbnail = tester.widget<CoverThumbnail>(
          find.descendant(of: row, matching: find.byType(CoverThumbnail)),
        );
        expect(thumbnail.covers.map((cover) => cover.url), [?result.imageUrl]);
        expect(thumbnail.covers.where((cover) => cover.persist), isEmpty);
      }
      expect(find.text(l.subscribedMark), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  testWidgets('the result appears at once and the feed fills in the details', (
    tester,
  ) async {
    final (app, api, library) = await _open(
      tester,
      size: const Size(400, 1650),
    );
    final l = app.strings;
    try {
      await _showResults(app, api, [_railway]);
      final thumbnail = find.descendant(
        of: _page,
        matching: find.byType(CoverThumbnail),
      );
      final rowCover = tester.widget<CoverThumbnail>(thumbnail);
      await app.row(_railway.title);
      final heading = find.text(_railway.title);
      expect(tester.widget<Text>(heading).style, headingStyle);
      expect(
        find.ancestor(
          of: heading,
          matching: find.byWidgetPredicate(
            (w) => w is Semantics && w.properties.header == true,
          ),
        ),
        findsOneWidget,
      );
      expect(find.text(_railway.author), findsOneWidget);
      final previewCover = tester.widget<CoverThumbnail>(thumbnail);
      expect(previewCover.side, rowCover.side);
      expect(previewCover.covers.single, rowCover.covers.single);
      expect(previewCover.covers.single.persist, isFalse);
      expect(find.text(l.syncLoading), findsOneWidget);
      expect(find.byType(PlainLinks), findsNothing);
      final preview = PodcastPreview(
        description: 'Vlaky a nádraží.',
        link: 'https://railway.example',
        episodeCount: 148,
        episodes: [
          (
            title: 'Vánoční vlak',
            publishedAt: DateTime(2026, 12, 24),
            durationS: 2700,
          ),
          (title: 'Zastávka', publishedAt: null, durationS: 85),
          (
            title: 'Přestup',
            publishedAt: DateTime(2018, 3, 5),
            durationS: null,
          ),
          (title: 'Návěstidlo', publishedAt: null, durationS: null),
          (title: 'Depo', publishedAt: null, durationS: null),
        ],
      );
      api.previews.single.response.complete(preview);
      await tester.pumpAndSettle();
      expect(find.text(l.syncLoading), findsNothing);
      final links = tester.widgetList<PlainLinks>(find.byType(PlainLinks));
      expect(links.map((w) => w.text), [preview.description, preview.link]);
      expect(links.first.style, buttonLabelStyle);
      expect(find.text(l.latestEpisodes(148)), findsOneWidget);
      expect(
        find.descendant(of: _preview, matching: find.byType(EinkRow)),
        findsNothing,
      );
      expect(
        find.descendant(of: _preview, matching: find.byType(Divider)),
        findsNothing,
      );
      final metadata = tester.widgetList<Text>(
        find.descendant(
          of: _preview,
          matching: find.byWidgetPredicate(
            (w) => w is Text && w.style == metadataStyle,
          ),
        ),
      );
      expect(metadata.map((w) => w.data), [
        '24. 12. 2026 · ${l.minutes(45)}',
        l.minutes(2),
        '5. 3. 2018',
      ]);
      for (final episode in preview.episodes) {
        expect(find.text(episode.title), findsOneWidget);
      }
      await tester.pump(doubleTapGuard);
      await app.tapText('Vánoční vlak');
      expect(_preview, findsOneWidget);
      expect(library.adds, isEmpty);
      await app.tap(_button(l.addPodcast));
      expect(library.adds.single.feedUrl, _railway.feedUrl);
      library.adds.single.response.complete();
      await tester.pumpAndSettle();
      expect(find.widgetWithText(EinkHeader, 'railway.example'), findsWidgets);
      expect(api.previews, hasLength(1));
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'a late reply cannot replace another preview or fill an empty feed',
    (tester) async {
      final (app, api, library) = await _open(tester);
      final l = app.strings;
      try {
        await _showResults(app, api, [_railway, _planes]);
        await app.row(_railway.title);
        await app.back();
        await tester.pump(doubleTapGuard);
        await app.row(_planes.title);
        expect(api.previews.map((p) => p.feedUrl), [
          _railway.feedUrl,
          _planes.feedUrl,
        ]);
        expect(
          find.descendant(of: _preview, matching: find.byType(CoverThumbnail)),
          findsNothing,
        );
        expect(tester.getTopLeft(find.text(_planes.title)).dx, 12);
        api.previews.last.response.complete(_empty);
        await tester.pumpAndSettle();
        expect(find.text(l.podcastEmpty), findsOneWidget);
        expect(find.text(l.latestEpisodes(0)), findsNothing);
        api.previews.first.response.complete(
          await DemoApiClient(library).previewPodcast(_railway.feedUrl),
        );
        await tester.pumpAndSettle();
        expect(find.byType(PlainLinks), findsNothing);
        expect(find.text(l.podcastEmpty), findsOneWidget);
        expect(find.text(_planes.title), findsOneWidget);
        await app.back();
        await tester.pump(doubleTapGuard);
        await app.row(_planes.title);
        expect(api.previews, hasLength(3));
        expect(find.text(l.syncLoading), findsOneWidget);
        await app.back();
        api.previews.last.response.completeError(OfflineException());
        await tester.pumpAndSettle();
        expect(find.byType(EinkError), findsNothing);
        expect(library.adds, isEmpty);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('preview retry distinguishes unusable feeds and older servers', (
    tester,
  ) async {
    final (app, api, _) = await _open(tester);
    final l = app.strings;
    try {
      await _showResults(app, api, [_railway]);
      await app.row(_railway.title);
      for (final (error, message) in [
        (ApiException(422, 'bad feed'), l.feedUnavailable),
        (ApiException(404, 'older server'), l.previewFailed),
        (OfflineException(), l.previewFailed),
      ]) {
        api.previews.last.response.completeError(error);
        await tester.pumpAndSettle();
        expect(find.widgetWithText(EinkError, message), findsOneWidget);
        expect(find.text(l.syncLoading), findsNothing);
        await app.tapText(l.retry, within: _preview);
        expect(find.byType(EinkError), findsNothing);
        expect(find.text(l.syncLoading), findsOneWidget);
      }
      expect(
        api.previews.map((p) => p.feedUrl),
        List.filled(4, _railway.feedUrl),
      );
      api.previews.last.response.complete(_empty);
      await tester.pumpAndSettle();
      expect(find.text(l.podcastEmpty), findsOneWidget);
      expect(find.text(l.retry), findsNothing);
    } finally {
      await app.finish();
    }
  });

  testWidgets('adding and retrying an add work even when the preview fails', (
    tester,
  ) async {
    final (app, api, library) = await _open(tester);
    final l = app.strings;
    try {
      await _showResults(app, api, [_planes]);
      await app.row(_planes.title);
      api.previews.single.response.completeError(
        ApiException(404, 'older server'),
      );
      await tester.pumpAndSettle();
      await tester.pump(doubleTapGuard);
      await app.tap(_button(l.addPodcast));
      library.adds.single.response.completeError(OfflineException());
      await tester.pumpAndSettle();
      expect(find.text(l.subscribeFailed), findsOneWidget);
      expect(find.text(l.previewFailed), findsOneWidget);
      await tester.pump(doubleTapGuard);
      await app.tap(_button(l.addPodcast));
      expect(find.text(l.subscribeFailed), findsNothing);
      expect(find.text(l.previewFailed), findsOneWidget);
      expect(library.adds.map((call) => call.feedUrl), [
        _planes.feedUrl,
        _planes.feedUrl,
      ]);
      library.adds.last.response.complete();
      await tester.pumpAndSettle();
      expect(_page, findsNothing);
      expect(find.widgetWithText(EinkHeader, 'planes.example'), findsWidgets);
      expect(api.previews, hasLength(1));
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'a double tap only opens details, then adding once survives Back while loading',
    (tester) async {
      final (app, api, library) = await _open(tester);
      final l = app.strings;
      try {
        await _showResults(app, api, [_railway, _planes]);
        await app.row(_railway.title);
        expect(find.byType(EinkDialogPanel), findsNothing);
        expect(find.widgetWithText(EinkHeader, l.aboutPodcast), findsOneWidget);
        expect(find.text(l.syncLoading), findsOneWidget);
        expect(api.previews.single.feedUrl, _railway.feedUrl);
        final button = _button(l.addPodcast);
        final size = tester.getSize(button);
        expect(size.width, tester.getSize(_page).width - 24);
        expect(tester.widget<EinkButton>(button).primary, isTrue);
        expect(tester.widget<EinkButton>(button).minHeight, 52);
        await tester.tap(button);
        await tester.pump();
        expect(library.adds, isEmpty);
        await tester.pump(doubleTapGuard);
        await app.tap(button);
        expect(library.adds.single.feedUrl, _railway.feedUrl);
        expect(tester.getSize(_button(l.addingPodcast)), size);
        await tester.pump(doubleTapGuard);
        await app.tap(_button(l.addingPodcast));
        expect(library.adds, hasLength(1));
        await app.back();
        expect(_preview, findsNothing);
        expect(_rowText(_railway, l.addingPodcast), findsOneWidget);
        expect(_rowText(_planes, l.addingPodcast), findsNothing);
        expect(_button(l.addingPodcast), findsNothing);
        expect(tester.widget<TextField>(_fields.first).enabled, isFalse);
        expect(tester.widget<TextField>(_fields.last).enabled, isFalse);
        await app.row(_planes.title);
        await app.tap(_button(l.search));
        expect(_preview, findsNothing);
        expect(api.previews, hasLength(1));
        expect(library.adds, hasLength(1));
        expect(api.searches, hasLength(1));

        library.adds.single.response.complete();
        await tester.pumpAndSettle();
        expect(_page, findsNothing);
        expect(
          find.widgetWithText(EinkHeader, 'railway.example'),
          findsWidgets,
        );
        await app.back();
        expect(find.byType(PodcastList), findsOneWidget);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('Back leaves both fields usable after a rebuild', (tester) async {
    final (app, api, library) = await _open(tester);
    try {
      await tester.enterText(_fields.last, 'https://pasted.example/feed');
      await _showResults(app, api, [_railway]);
      await tester.showKeyboard(_fields.first);
      await app.row(_railway.title);
      await app.services.sync.syncNow();
      await tester.pump();
      await app.tap(find.byIcon(Icons.arrow_back));
      expect(tester.widget<TextField>(_fields.first).controller!.text, 'vlak');
      expect(
        tester.widget<TextField>(_fields.last).controller!.text,
        'https://pasted.example/feed',
      );
      expect(tester.widget<TextField>(_fields.first).enabled, isTrue);
      expect(tester.widget<TextField>(_fields.last).enabled, isTrue);
      expect(library.adds, isEmpty);
      expect(_rowText(_railway, app.strings.addingPodcast), findsNothing);
      await app.back();
      expect(_page, findsNothing);
      expect(find.byType(PodcastList), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'Back keeps the results at the same scroll position with row errors',
    (tester) async {
      final (app, api, library) = await _open(tester);
      final l = app.strings;
      try {
        final results = [
          for (var i = 0; i < 16; i++)
            (
              feedUrl: 'https://railway.example/$i',
              title: 'Vlak $i',
              author: 'Nádraží',
              imageUrl: null,
              subscribed: false,
            ),
        ];
        await _showResults(app, api, results);
        final row = find.widgetWithText(EinkRow, 'Vlak 9');
        await app.scrollTo(row, _page);
        await tester.pumpAndSettle();
        await app.tap(row);
        await tester.pump(doubleTapGuard);
        await app.tap(_button(l.addPodcast));
        library.adds.single.response.completeError(OfflineException());
        await tester.pumpAndSettle();
        await app.back();
        expect(_rowText(results[9], l.subscribeFailed), findsOneWidget);
        final oldTop = tester.getTopLeft(row);
        final offset = Scrollable.of(tester.element(row)).position.pixels;
        expect(offset, greaterThan(0));
        await tester.pump(doubleTapGuard);
        await app.row('Vlak 10');
        expect(find.text(l.subscribeFailed), findsNothing);
        expect(_preview, findsOneWidget);
        await app.back();
        expect(Scrollable.of(tester.element(row)).position.pixels, offset);
        expect(tester.getTopLeft(row), oldTop);
        expect(_rowText(results[9], l.subscribeFailed), findsOneWidget);
        expect(api.searches, hasLength(1));
        await app.scrollTo(_button(l.search), _page, delta: -150);
        expect(
          tester.widget<TextField>(_fields.first).controller!.text,
          'vlak',
        );
        await app.back();
        expect(_page, findsNothing);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets(
    'the Linux detail pane keeps a preview across layouts and closes on Escape or Ctrl+N',
    (tester) async {
      final (app, api, _) = await _open(tester, desktopFont: font);
      final l = app.strings;
      try {
        await _showResults(app, api, [_railway]);
        await app.row(_railway.title);
        expect(find.byType(PodcastList), findsOneWidget);
        expect(tester.getTopLeft(_preview).dx, greaterThan(0));
        expect(find.widgetWithText(EinkHeader, l.aboutPodcast), findsOneWidget);
        tester.view.physicalSize = paperlikeSize;
        await tester.pumpAndSettle();
        expect(find.byType(PodcastList), findsNothing);
        expect(find.text(l.syncLoading), findsOneWidget);
        api.previews.single.response.complete(_empty);
        await tester.pumpAndSettle();
        expect(find.text(l.podcastEmpty), findsOneWidget);
        tester.view.physicalSize = dasungSize;
        await tester.pumpAndSettle();
        expect(find.byType(PodcastList), findsOneWidget);
        expect(find.text(l.podcastEmpty), findsOneWidget);
        expect(api.previews, hasLength(1));
        await app.press(LogicalKeyboardKey.escape);
        expect(_preview, findsNothing);
        expect(find.widgetWithText(EinkRow, _railway.title), findsOneWidget);
        expect(
          tester.widget<TextField>(_fields.first).controller!.text,
          'vlak',
        );
        await tester.pump(doubleTapGuard);
        await app.row(_railway.title);
        expect(_preview, findsOneWidget);
        await app.press(LogicalKeyboardKey.keyN, control: true);
        expect(_preview, findsNothing);
        expect(find.widgetWithText(EinkHeader, l.addPodcast), findsOneWidget);
        expect(_fields, findsNWidgets(2));
        await app.press(LogicalKeyboardKey.escape);
        expect(_page, findsNothing);
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets('the preview fits 250 logical pixels at 180% text', (
    tester,
  ) async {
    final (app, api, library) = await _open(tester, size: const Size(250, 720));
    try {
      await _showResults(app, api, [_railway]);
      await app.row(_railway.title);
      final preview = await DemoApiClient(library)
          .previewPodcast(_railway.feedUrl);
      api.previews.single.response.complete(preview);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await app.scrollTo(find.text(preview.episodes.last.title), _preview);
      await tester.pumpAndSettle();
      expect(
        find.text(preview.episodes.last.title).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    } finally {
      await app.finish();
    }
  });

  testWidgets('result rows span the page and align the thumbnail at the top', (
    tester,
  ) async {
    final (app, api, library) = await _open(tester);
    final long = (await DemoApiClient(library).searchDirectory('vlak')).last;
    try {
      await _showResults(app, api, [long]);
      final row = find.widgetWithText(EinkRow, long.title);
      expect(tester.getRect(row).left, 0);
      expect(tester.getRect(row).right, tester.getSize(_page).width);
      expect(tester.getRect(_fields.first).left, 12);
      expect(tester.getRect(_fields.last).left, 12);
      final top = tester.getRect(row).top + 10;
      final thumbnail = find.descendant(
        of: row,
        matching: find.byType(CoverThumbnail),
      );
      expect(tester.getRect(thumbnail).top, top);
      expect(
        tester.getRect(find.text(app.strings.addPodcastHelp)).top,
        tester.getRect(row).bottom + 24,
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets('an already subscribed result opens without asking', (
    tester,
  ) async {
    final (app, api, library) = await _open(tester);
    final show = (await DemoApiClient(library).searchDirectory('vlak')).first;
    expect(show.subscribed, isTrue);
    try {
      await _showResults(app, api, [show]);
      await app.row(show.title);
      expect(find.byType(EinkDialogPanel), findsNothing);
      expect(api.previews, isEmpty);
      expect(library.adds.single.feedUrl, show.feedUrl);
      library.adds.single.response.complete();
      await tester.pumpAndSettle();
      expect(_page, findsNothing);
      expect(
        find.widgetWithText(EpisodeList, app.episode(101)),
        findsOneWidget,
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets('a failed directory add shows a row error and can be retried', (
    tester,
  ) async {
    final (app, api, library) = await _open(tester);
    final l = app.strings;
    try {
      await _showResults(app, api, [_planes, _railway]);
      expect(_rowText(_planes, ''), findsNothing);
      for (final (Object error, label) in [
        (ApiException(422, 'test failure'), l.feedUnavailable),
        (ApiException(502, 'test failure'), l.subscribeFailed),
        (OfflineException(), l.subscribeFailed),
      ]) {
        await app.row(_planes.title);
        expect(find.text(_planes.title), findsOneWidget);
        expect(find.text(''), findsNothing);
        await tester.pump(doubleTapGuard);
        await app.tap(_button(l.addPodcast));
        expect(find.byType(EinkError), findsNothing);
        library.adds.last.response.completeError(error);
        await tester.pumpAndSettle();
        final addError = find.widgetWithText(EinkError, label);
        expect(addError, findsOneWidget);
        expect(
          tester.getTopLeft(addError).dy,
          greaterThan(tester.getBottomLeft(_button(l.addPodcast)).dy),
        );
        expect(
          tester.getBottomLeft(addError).dy,
          lessThan(tester.getTopLeft(find.text(l.syncLoading)).dy),
        );
        await app.back();
        final inRow = find.descendant(
          of: find.widgetWithText(EinkRow, _planes.title),
          matching: find.widgetWithText(EinkError, label),
        );
        expect(inRow, findsOneWidget);
        expect(tester.widget<EinkError>(inRow).liveRegion, isFalse);
        expect(
          tester
              .widget<RichText>(
                find.descendant(of: inRow, matching: find.byType(RichText)),
              )
              .text
              .style
              ?.fontSize,
          detailStyle.fontSize,
        );
        expect(_rowText(_railway, label), findsNothing);
        expect(tester.widget<TextField>(_fields.last).enabled, isTrue);
        await tester.pump(doubleTapGuard);
      }
      expect(library.adds.map((call) => call.feedUrl), [
        _planes.feedUrl,
        _planes.feedUrl,
        _planes.feedUrl,
      ]);
      await app.tap(_button(l.search));
      api.searches.last.response.complete([_planes, _railway]);
      await tester.pumpAndSettle();
      expect(find.byType(EinkError), findsNothing);
    } finally {
      await app.finish();
    }
  });

  testWidgets('Linux keys still work after a search', (tester) async {
    final (app, api, _) = await _open(tester, desktopFont: font);
    final l = app.strings;
    try {
      await tester.enterText(_fields.first, 'vlak');
      await tester.tap(_button(l.search), kind: PointerDeviceKind.mouse);
      api.searches.single.response.completeError(OfflineException());
      await tester.pumpAndSettle();
      expect(find.text(l.directoryOffline), findsOneWidget);
      expect(tester.testTextInput.isVisible, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(tester.widget<TextField>(_fields.first).controller!.text, 'vlak');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(_page, findsNothing);
    } finally {
      await app.finish();
    }
  });

  testWidgets('a pasted feed address still adds directly', (tester) async {
    final (app, api, library) = await _open(tester);
    final l = app.strings;
    try {
      const address = 'https://pasted.example/feed.xml';
      await tester.enterText(_fields.last, '  $address ');
      await app.tap(_button(l.addPodcast), within: _page);
      expect(tester.testTextInput.isVisible, isFalse);
      expect(library.adds.single.feedUrl, address);
      expect(_button(l.addingPodcast), findsOneWidget);
      expect(find.byType(EinkDialogPanel), findsNothing);
      expect(api.searches, isEmpty);
      expect(api.previews, isEmpty);
      library.adds.single.response.complete();
      await tester.pumpAndSettle();
      expect(_page, findsNothing);
      expect(find.widgetWithText(EinkHeader, 'pasted.example'), findsWidgets);
    } finally {
      await app.finish();
    }
  });

  testWidgets('Back from the player keeps the search and its results', (
    tester,
  ) async {
    final (app, api, _) = await _open(tester);
    final result = find.widgetWithText(EinkRow, _planes.title);
    try {
      await _showResults(app, api, [_railway, _planes]);
      await app.mini(app.episode(101));
      expect(_page, findsNothing);
      await app.back();
      expect(result, findsOneWidget);
      expect(tester.widget<TextField>(_fields.first).controller!.text, 'vlak');
    } finally {
      await app.finish();
    }
  });

  testWidgets('opening a podcast closes every Add page on Linux', (
    tester,
  ) async {
    final (app, _, _) = await _open(tester, desktopFont: font);
    try {
      await app.row(app.strings.addPodcast);
      await app.row(app.services.library.podcasts.first.title);
      expect(_page, findsNothing);
      expect(find.byType(EpisodeList), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  testWidgets('a playback error steps aside for the keyboard', (tester) async {
    final (app, _, _) = await _open(tester);
    final failed = app.services.library.episode(201)!;
    final problem = find.text(
      '${failed.title}\n${app.strings.playbackLoadFailed}',
    );
    try {
      app.engine.loadError = StateError('Playback failed');
      await expectLater(app.services.player.play(failed.id), throwsStateError);
      await tester.pumpAndSettle();
      expect(problem, findsOneWidget);
      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      await tester.pumpAndSettle();
      expect(problem, findsNothing);
      expect(find.byType(MiniPlayer), findsOneWidget);
      expect(tester.takeException(), isNull);
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      expect(problem, findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  testWidgets('a podcast added under the player opens on Back', (tester) async {
    final (app, _, library) = await _open(tester);
    try {
      await tester.enterText(_fields.last, 'https://pasted.example/feed.xml');
      await app.tap(_button(app.strings.addPodcast), within: _page);
      await app.mini(app.episode(101));
      library.adds.single.response.complete();
      await tester.pumpAndSettle();
      expect(find.byType(PlayerPage), findsOneWidget);
      await app.back();
      expect(find.widgetWithText(EinkHeader, 'pasted.example'), findsWidgets);
      await app.back();
      expect(find.byType(PodcastList), findsOneWidget);
    } finally {
      await app.finish();
    }
  });
}

Future<(UiHarness, _DirectoryApi, _DirectoryLibrary)> _open(
  WidgetTester tester, {
  String? desktopFont,
  Size? size,
}) async {
  final library = _DirectoryLibrary();
  final api = _DirectoryApi(library);
  final app = await UiHarness.open(
    tester,
    size: size ?? (desktopFont == null ? const Size(360, 720) : dasungSize),
    desktopFont: desktopFont,
    library: library,
    playerCover: true,
    configure: (demo) {
      (demo.sync as DemoSyncService).api = api;
      return demo;
    },
  );
  await app.section(LibrarySection.podcasts);
  await app.row(app.strings.addPodcast);
  return (app, api, library);
}

Future<void> _showResults(
  UiHarness app,
  _DirectoryApi api,
  List<DirectoryPodcast> results,
) async {
  await app.tester.enterText(_fields.first, 'vlak');
  await app.tap(_button(app.strings.search));
  api.searches.single.response.complete(results);
  await app.tester.pumpAndSettle();
}

class _DirectoryApi extends DemoApiClient {
  _DirectoryApi(super.library);

  final searches =
      <({String query, Completer<List<DirectoryPodcast>> response})>[];
  final previews = <({String feedUrl, Completer<PodcastPreview> response})>[];

  @override
  Future<PodcastPreview> previewPodcast(String feedUrl, {Duration? timeout}) {
    final response = Completer<PodcastPreview>();
    previews.add((feedUrl: feedUrl, response: response));
    return response.future;
  }

  @override
  Future<List<DirectoryPodcast>> searchDirectory(
    String query, {
    Duration? timeout,
  }) {
    final response = Completer<List<DirectoryPodcast>>();
    searches.add((query: query, response: response));
    return response.future;
  }
}

class _DirectoryLibrary extends DemoLibrary {
  final adds = <({String feedUrl, Completer<void> response})>[];

  @override
  Future<Podcast> subscribe(String feedUrl) async {
    final response = Completer<void>();
    adds.add((feedUrl: feedUrl, response: response));
    await response.future;
    return super.subscribe(feedUrl);
  }
}

import 'dart:async';
import 'dart:ui' as ui;

import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/ui/cover_image.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/episode_text.dart';
import 'package:easypodcast/ui/episode_page.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:easypodcast/ui/player_views.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'fixtures/demo_api.dart';
import 'fixtures/demo_library.dart';
import 'ui_test_support.dart';

void main() {
  testWidgets('only recently published unplayed episodes are labelled new', (
    tester,
  ) async {
    final now = DateTime.now();
    const podcast = Podcast(
      id: 1,
      feedUrl: 'https://podcast.example/feed.xml',
      title: 'Příběhy pod lampou',
    );
    final episodes = [
      for (final (id, date, removed) in [
        (1, now.subtract(const Duration(days: 29, hours: 23)), false),
        (2, now.subtract(const Duration(days: 29, hours: 23)), true),
        (3, now.subtract(const Duration(days: 30, hours: 1)), false),
        (4, null, false),
      ])
        Episode(
          id: id,
          podcastId: podcast.id,
          title: 'Příběh $id',
          enclosureUrl: 'https://podcast.example/$id.mp3',
          publishedAt: date,
          removedFromFeed: removed,
          durationS: 2700,
        ),
    ];
    final library = DemoLibrary.withContent((
      podcasts: {podcast.id: podcast},
      episodes: {for (final episode in episodes) episode.id: episode},
      states: {},
      queue: QueueState(episodeIds: const [1, 3, 4], updatedAt: now),
    ));
    final app = await UiHarness.open(
      tester,
      size: palmaSize,
      textScale: palmaTextScale,
      library: library,
    );
    void expectLabel(String title, String label, {bool bold = false}) {
      final metadata = tester.widget<Text>(
        _inRow(
          title,
          find.byWidgetPredicate(
            (widget) => widget is Text && widget.textSpan != null,
          ),
        ),
      );
      final status =
          (metadata.textSpan as TextSpan).children!.first as TextSpan;
      expect(status.text, label, reason: title);
      expect(status.style?.fontWeight, bold ? FontWeight.w700 : null);
    }

    try {
      await app.section(LibrarySection.newEpisodes);
      expect(tester.widget<EpisodeList>(find.byType(EpisodeList)).episodes, [
        episodes.first,
      ]);

      await app.section(LibrarySection.podcasts);
      await app.row(podcast.title);
      expectLabel(app.episode(1), 'nový', bold: true);
      expectLabel(app.episode(2), 'nový', bold: true);
      expectLabel(app.episode(3), 'nepřehraný');
      expectLabel(app.episode(4), 'nepřehraný');

      await library.setShowInNewEpisodes(podcast.id, false);
      await tester.pumpAndSettle();
      expectLabel(app.episode(1), 'nový', bold: true);

      await app.back();
      await app.section(LibrarySection.search);
      await tester.enterText(find.byType(TextField), 'příběh');
      await tester.pump();
      expectLabel(app.episode(1), 'nový', bold: true);
      expectLabel(app.episode(3), 'nepřehraný');
      await app.back();
      await app.section(LibrarySection.queue);
      for (final (index, id) in [1, 3, 4].indexed) {
        final label = id == 1 ? 'nový' : 'nepřehraný';
        final title = app.strings.numberedTitle(index + 1, app.episode(id));
        expectLabel(title, label);
        await app.row(title);
        expect(
          find.text('$label$metadataSeparator${app.strings.minutes(45)}'),
          findsOneWidget,
        );
        await app.back();
      }
    } finally {
      await app.finish();
    }
  });

  testWidgets('a decorative clock precedes only the remaining time', (
    tester,
  ) async {
    final app = await UiHarness.open(tester);
    final strings = app.strings;
    final library = app.services.library;
    Finder clock(int id) =>
        _inRow(app.episode(id), find.byIcon(Icons.schedule));
    Finder status(int id, String label) =>
        _inRow(app.episode(id), find.textContaining(label));
    try {
      final remaining = status(101, strings.remaining(strings.minutes(23)));
      final icon = tester.widget<Icon>(clock(101));
      expect(icon.size, 16);
      expect(icon.color, Colors.black);
      expect(icon.semanticLabel, isNull);
      expect(
        tester.getRect(clock(101)).right,
        lessThan(tester.getRect(remaining).left),
      );

      await app.services.player.play(101);
      await tester.pumpAndSettle();
      expect(status(101, strings.statePlaying), findsOneWidget);
      expect(clock(101), findsNothing);

      await library.recordPosition(204, const Duration(minutes: 70));
      await tester.pumpAndSettle();
      expect(
        status(204, strings.elapsed(strings.hoursMinutes(1, 10))),
        findsOneWidget,
      );
      expect(clock(204), findsNothing);

      await app.section(LibrarySection.podcasts);
      await app.scrollToRow(
        library.podcast(1)!.title,
        find.byType(PodcastList),
      );
      for (final (id, label) in [
        (102, strings.stateNew),
        (107, strings.statePlayed),
      ]) {
        await app.scrollTo(
          find.widgetWithText(EinkRow, app.episode(id)),
          find.byType(EpisodeList),
        );
        expect(status(id, label), findsOneWidget);
        expect(clock(id), findsNothing);
      }
    } finally {
      await app.finish();
    }
  });

  testWidgets('list thumbnails show in the library lists', (tester) async {
    final app = await UiHarness.open(tester, playerCover: true);
    final podcast = app.services.library.podcast(1)!;
    final title = app.episode(101);
    try {
      final artwork = _inRow(title, find.byType(RawImage));
      final name = _inRow(title, find.text(podcast.title));
      expect(tester.widget<RawImage>(artwork).image, isNotNull);
      expect(tester.getSize(artwork).aspectRatio, 1);
      expect(
        tester.getCenter(artwork).dy,
        moreOrLessEquals(tester.getCenter(name).dy, epsilon: 1),
      );
      expect(
        tester.getTopLeft(name).dx,
        greaterThan(tester.getTopRight(artwork).dx),
      );
      final episodeTitle = _inRow(title, find.text(title));
      expect(
        tester.getTopLeft(episodeTitle).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(artwork).dy),
      );
      expect(
        tester.getTopLeft(episodeTitle).dx,
        lessThan(tester.getTopLeft(artwork).dx + 1),
      );

      await app.section(LibrarySection.podcasts);
      final podcastRow = find.widgetWithText(EinkRow, podcast.title);
      await app.scrollTo(podcastRow, find.byType(PodcastList));
      expect(
        tester
            .widget<RawImage>(_inRow(podcast.title, find.byType(RawImage)))
            .image,
        isNotNull,
      );

      await app.tap(podcastRow);
      expect(_inRow(title, find.byType(Image)), findsNothing);
      expect(
        tester.widget<EinkRow>(find.widgetWithText(EinkRow, title)).leading,
        isNull,
      );
    } finally {
      await app.finish();
    }
  });

  testWidgets(
    'lists that mix podcasts show podcast covers and a podcast its episodes\' own',
    (tester) async {
      final now = DateTime.now();
      const withCover = Podcast(
        id: 1,
        feedUrl: 'https://podcast.example/1/feed.xml',
        title: 'Příběhy pod lampou',
        imageUrl: 'https://podcast.example/1/cover.png',
      );
      const withoutCover = Podcast(
        id: 2,
        feedUrl: 'https://podcast.example/2/feed.xml',
        title: 'Noční vlak',
      );
      const ownCover = 'https://podcast.example/1/own.png';
      const brokenCover = 'https://podcast.example/1/broken.png';
      const onlyCover = 'https://podcast.example/2/own.png';
      final episodes = [
        for (final (id, podcast, cover) in [
          (1, withCover, ownCover),
          (2, withCover, brokenCover),
          (3, withCover, null),
          (4, withoutCover, onlyCover),
          (5, withoutCover, null),
          (6, withCover, withCover.imageUrl),
        ])
          Episode(
            id: id,
            podcastId: podcast.id,
            title: 'Díl $id',
            enclosureUrl: 'https://podcast.example/$id.mp3',
            imageUrl: cover,
            publishedAt: now.subtract(Duration(hours: id)),
          ),
      ];
      final app = await UiHarness.open(
        tester,
        library: DemoLibrary.withContent((
          podcasts: {withCover.id: withCover, withoutCover.id: withoutCover},
          episodes: {for (final episode in episodes) episode.id: episode},
          states: {},
          queue: QueueState(episodeIds: const [], updatedAt: now),
        )),
      );
      tester.view
        ..devicePixelRatio = 2
        ..physicalSize = const Size(720, 3200);
      final api = app.services.api;
      final podcastCover = CoverImage(withCover.imageUrl!);
      final images = <(CoverImage, double), ui.Image?>{};
      for (final (cover, side) in [
        (podcastCover, 44.0),
        (podcastCover, 52.0),
        (EpisodeThumbnail(api, 1, ownCover), 52.0),
        (EpisodeThumbnail(api, 4, onlyCover), 52.0),
      ]) {
        images[(cover, side)] = await _cacheThumbnail(
          cover,
          side: side,
          pixelRatio: 2,
        );
      }
      final broken = Completer<ImageInfo>();
      await _cacheThumbnail(
        EpisodeThumbnail(api, 2, brokenCover),
        frame: broken.future,
        side: 52,
        pixelRatio: 2,
      );
      bool shows(int id, CoverImage cover, double side) => tester
          .widget<RawImage>(_inRow('Díl $id', find.byType(RawImage)))
          .image!
          .isCloneOf(images[(cover, side)]!);
      ResizeImage firstCover(int id) =>
          tester
                  .widget<Image>(_inRow('Díl $id', find.byType(Image)).first)
                  .image
              as ResizeImage;
      Widget? leading(int id) => tester
          .widget<EinkRow>(find.widgetWithText(EinkRow, 'Díl $id'))
          .leading;
      double titleLeft(int id) =>
          tester.getTopLeft(_inRow('Díl $id', find.text('Díl $id'))).dx;
      try {
        await app.section(LibrarySection.newEpisodes);
        expect(shows(1, podcastCover, 44), isTrue);
        expect(firstCover(1).imageProvider, isNot(isA<EpisodeThumbnail>()));
        expect(leading(1), isNull);
        expect(_inRow('Díl 4', find.byType(CoverThumbnail)), findsNothing);
        expect(_inRow('Díl 4', find.text(withoutCover.title)), findsOneWidget);
        expect(
          find.byWidgetPredicate(
            (widget) =>
                widget is Image &&
                (widget.image as ResizeImage).imageProvider is EpisodeThumbnail,
          ),
          findsNothing,
        );

        await app.section(LibrarySection.podcasts);
        await app.row(withCover.title);
        broken.completeError(const FormatException('Cover image unavailable'));
        await tester.pumpAndSettle();

        expect(shows(1, EpisodeThumbnail(api, 1, ownCover), 52), isTrue);
        expect(firstCover(1).width, 104);
        expect(
          firstCover(1).imageProvider,
          isA<EpisodeThumbnail>().having((cover) => cover.episodeId, 'id', 1),
        );
        final thumbnail = _inRow('Díl 1', find.byType(RawImage));
        expect(tester.getTopRight(thumbnail).dx, lessThan(titleLeft(1)));
        expect(
          tester.getTopLeft(thumbnail).dy,
          tester.getTopLeft(_inRow('Díl 1', find.text('Díl 1'))).dy,
        );
        expect(_inRow('Díl 1', find.text(withCover.title)), findsNothing);
        expect(shows(2, podcastCover, 52), isTrue);
        expect(
          tester
              .widget<ColorFiltered>(
                find.ancestor(
                  of: _inRow('Díl 2', find.byType(RawImage)),
                  matching: find.byType(ColorFiltered),
                ),
              )
              .colorFilter,
          coverGrayscale,
        );
        expect(shows(3, podcastCover, 52), isTrue);
        expect(firstCover(6).imageProvider, isNot(isA<EpisodeThumbnail>()));
        expect(shows(6, podcastCover, 52), isTrue);

        await app.row('Díl 1');
        final page = find.byType(EpisodePage);
        final art = find.descendant(of: page, matching: find.byType(CoverArt));
        expect(tester.widget<CoverArt>(art).urls, [
          ownCover,
          withCover.imageUrl,
        ]);
        final title = find.descendant(of: page, matching: find.text('Díl 1'));
        expect(
          tester.getBottomLeft(art).dy,
          lessThanOrEqualTo(tester.getTopLeft(title).dy),
        );
        expect(tester.getTopLeft(art).dx, tester.getTopLeft(title).dx);

        await app.back();
        await app.back();
        await app.row(withoutCover.title);
        expect(shows(4, EpisodeThumbnail(api, 4, onlyCover), 52), isTrue);
        expect(leading(5), isA<CoverThumbnail>());
        expect(_inRow('Díl 5', find.byType(Image)), findsNothing);
        expect(titleLeft(5), titleLeft(4));

        await app.row(app.strings.searchThisPodcast);
        await tester.enterText(find.byType(TextField), 'Díl 5');
        await tester.pump();
        expect(find.widgetWithText(EinkRow, 'Díl 4'), findsNothing);
        expect(leading(5), isA<CoverThumbnail>());
      } finally {
        await app.finish();
      }
    },
  );

  testWidgets(
    'a podcast list restored on Back loads only the covers it shows',
    (tester) async {
      final now = DateTime.now();
      const podcast = Podcast(
        id: 1,
        feedUrl: 'https://podcast.example/feed.xml',
        title: 'Noční vlak',
      );
      String cover(int id) => 'https://podcast.example/$id.png';
      final episodes = {
        for (var id = 1; id <= 40; id++)
          id: Episode(
            id: id,
            podcastId: podcast.id,
            title: 'Díl $id',
            enclosureUrl: 'https://podcast.example/$id.mp3',
            imageUrl: cover(id),
            publishedAt: now.subtract(Duration(hours: id)),
          ),
      };
      final app = await UiHarness.open(
        tester,
        library: DemoLibrary.withContent((
          podcasts: {podcast.id: podcast},
          episodes: episodes,
          states: {},
          queue: QueueState(episodeIds: const [], updatedAt: now),
        )),
      );
      // Without a cache directory every cover goes straight to the server.
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(paths, (_) async => null);
      final requested = (app.services.api as DemoApiClient).thumbnailRequests;
      try {
        await app.section(LibrarySection.podcasts);
        await app.row(podcast.title);
        final list = find.descendant(
          of: find.byType(EpisodeList),
          matching: find.byType(Scrollable),
        );
        final position = tester.state<ScrollableState>(list.first).position;
        position.jumpTo(position.maxScrollExtent);
        await tester.pumpAndSettle();
        expect(requested, isNot(contains(20)));

        await app.row('Díl 40');
        expect(list, findsNothing);
        requested.clear();
        await app.back();

        expect(find.text('Díl 40'), findsOneWidget);
        expect(requested, contains(40));
        expect(requested, isNot(contains(20)));
      } finally {
        messenger.setMockMethodCallHandler(paths, null);
        PaintingBinding.instance.imageCache.clear();
        await app.finish();
      }
    },
  );

  testWidgets('a cover already in memory shows in the first frame', (
    tester,
  ) async {
    const cover = CoverImage('https://podcast.example/warm.png');
    final image = await _cacheThumbnail(cover);
    await tester.pumpWidget(
      const MediaQuery(
        data: MediaQueryData(),
        child: CoverThumbnail([cover], side: 44),
      ),
    );
    expect(
      tester.widget<RawImage>(find.byType(RawImage)).image!.isCloneOf(image!),
      isTrue,
    );
  });

  testWidgets('the row text stays in place while its cover loads', (
    tester,
  ) async {
    const url = 'https://podcast.example/loading.png';
    final frame = Completer<ImageInfo>();
    await _cacheThumbnail(const CoverImage(url), frame: frame.future);

    final app = await UiHarness.open(
      tester,
      library: DemoLibrary(firstPodcastCover: url),
    );
    final podcast = app.services.library.podcast(1)!.title;
    final name = _inRow(app.episode(101), find.text(podcast));
    final cover = _inRow(app.episode(101), find.byType(RawImage));
    try {
      final left = tester.getTopLeft(name).dx;
      expect(tester.widget<RawImage>(cover).image, isNull);

      frame.complete(ImageInfo(image: _blackImage(52)));

      await tester.pumpAndSettle();
      expect(tester.widget<RawImage>(cover).image, isNotNull);
      expect(tester.getTopLeft(name).dx, left);
    } finally {
      await app.finish();
    }
  });
}

Finder _inRow(String title, Finder matching) => find.descendant(
  of: find.widgetWithText(EinkRow, title),
  matching: matching,
);

Future<ui.Image?> _cacheThumbnail(
  CoverImage cover, {
  Future<ImageInfo>? frame,
  double side = 44,
  double pixelRatio = 1,
}) async {
  final image = frame == null ? _blackImage(side.round()) : null;
  final key = await cover
      .resized(side, pixelRatio)
      .obtainKey(ImageConfiguration.empty);
  final cache = PaintingBinding.instance.imageCache;
  cache.putIfAbsent(
    key,
    () => OneFrameImageStreamCompleter(
      frame ?? Future.value(ImageInfo(image: image!.clone())),
    ),
  );
  addTearDown(() {
    cache.evict(key);
    image?.dispose();
  });
  return image;
}

ui.Image _blackImage(int side) {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(Colors.black, BlendMode.src);
  final picture = recorder.endRecording();
  final image = picture.toImageSync(side, side);
  picture.dispose();
  return image;
}

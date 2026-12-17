import 'dart:async';
import 'dart:ui' as ui;

import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/ui/cover_image.dart';
import 'package:easypodcast/ui/eink_widgets.dart';
import 'package:easypodcast/ui/episode_text.dart';
import 'package:easypodcast/ui/library_views.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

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

  testWidgets('episode rows show their own cover before the podcast cover', (
    tester,
  ) async {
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
    final images = {
      for (final url in [withCover.imageUrl!, ownCover, onlyCover])
        url: await _cacheThumbnail(url),
    };
    final broken = Completer<ImageInfo>();
    await _cacheThumbnail(brokenCover, broken.future);
    final app = await UiHarness.open(
      tester,
      size: const Size(360, 1600),
      library: DemoLibrary.withContent((
        podcasts: {withCover.id: withCover, withoutCover.id: withoutCover},
        episodes: {for (final episode in episodes) episode.id: episode},
        states: {},
        queue: QueueState(episodeIds: const [], updatedAt: now),
      )),
    );
    bool shows(int id, String url) => tester
        .widget<RawImage>(_inRow('Díl $id', find.byType(RawImage)))
        .image!
        .isCloneOf(images[url]!);
    try {
      await app.section(LibrarySection.newEpisodes);
      broken.completeError(const FormatException('Cover image unavailable'));
      await tester.pumpAndSettle();

      expect(shows(1, ownCover), isTrue);
      expect(shows(2, withCover.imageUrl!), isTrue);
      expect(shows(3, withCover.imageUrl!), isTrue);
      expect(shows(4, onlyCover), isTrue);
      expect(_inRow('Díl 5', find.byType(Image)), findsNothing);
      expect(_inRow('Díl 5', find.text(withoutCover.title)), findsOneWidget);
    } finally {
      await app.finish();
    }
  });

  testWidgets('the row text stays in place while its cover loads', (
    tester,
  ) async {
    const url = 'https://podcast.example/loading.png';
    final frame = Completer<ImageInfo>();
    final thumbnail = const CoverImage(url).resized(44, 1);
    final key = await thumbnail.obtainKey(ImageConfiguration.empty);
    final cache = PaintingBinding.instance.imageCache;
    cache.putIfAbsent(key, () => OneFrameImageStreamCompleter(frame.future));
    addTearDown(() => cache.evict(key));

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

      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(Colors.black, BlendMode.src);
      final picture = recorder.endRecording();
      frame.complete(ImageInfo(image: picture.toImageSync(52, 52)));
      picture.dispose();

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
  String url, [
  Future<ImageInfo>? frame,
]) async {
  ui.Image? image;
  if (frame == null) {
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.black, BlendMode.src);
    final picture = recorder.endRecording();
    image = picture.toImageSync(44, 44);
    picture.dispose();
  }
  final key = await CoverImage(url)
      .resized(44, 1)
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

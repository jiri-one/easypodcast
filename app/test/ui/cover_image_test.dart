import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/ui/cover_image.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as path;

import 'fixtures/cover_cache.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'prefetch stores the raw bytes and only touches a cached cover',
    () async {
      final cache = await coverCache(binding);
      const url = 'https://podcast.example/episode.png';
      const bytes = [1, 2, 3];
      var requests = 0;
      await http.runWithClient(
        () async {
          await CoverImage.prefetch(url);
          final file = await cache.list().single as File;
          expect(await file.readAsBytes(), bytes);
          await file.setLastModified(DateTime.utc(2025));
          await CoverImage.prefetch(url);
          expect(
            (await file.lastModified()).isAfter(DateTime.utc(2025, 2)),
            isTrue,
          );
        },
        () => MockClient((_) async {
          requests++;
          return http.Response.bytes(bytes, 200);
        }),
      );
      expect(requests, 1);
    },
  );

  test('artwork takes GIF and WebP but skips an empty episode cover', () async {
    await coverCache(binding);
    final podcastCover = await _coverBytes();
    final gif = base64Decode(
      'R0lGODdhAQABAIEAADg4OAAAAAAAAAAAACwAAAAAAQABAAAIBAABBAQAOw==',
    );
    final webp = base64Decode(
      'UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAdQnOIUp/+BiOh/AAA=',
    );
    final bodies = {
      'podcast.png': podcastCover,
      'episode.gif': gif,
      'episode.webp': webp,
      'empty.png': Uint8List(0),
    };
    Future<List<int>> shown(String episodeCover) async {
      final art = await CoverImage.artwork(_episode(episodeCover), _podcast);
      return File.fromUri(art!).readAsBytes();
    }

    await http.runWithClient(
      () async {
        expect(await shown('episode.gif'), gif);
        expect(await shown('episode.webp'), webp);
        expect(await shown('empty.png'), podcastCover);
      },
      () => MockClient(
        (request) async =>
            http.Response.bytes(bodies[request.url.pathSegments.single]!, 200),
      ),
    );
  });

  test('list artwork points the provider at cached images only', () async {
    final cache = await coverCache(binding);
    final image = await _coverBytes();
    final bodies = {
      'podcast.png': image,
      'episode.png': image,
      'page.png': utf8.encode('<html></html>'),
    };
    var requests = 0;
    await http.runWithClient(
      () async {
        expect(await CoverImage.listArtwork(null, _podcast), isNull);
        Future<Uri> provided(String cover) async {
          final file = await CoverImage.prefetch(
            'https://podcast.example/$cover',
          );
          return Uri.parse(
            'content://one.jiri.easypodcast.covers/${path.basename(file!.path)}',
          );
        }

        final podcastCover = await provided('podcast.png');
        final episodeCover = await provided('episode.png');
        await provided('page.png');

        Future<Uri?> listed(Episode? episode) =>
            CoverImage.listArtwork(episode, _podcast);
        final podcastFile = File(
          path.join(cache.path, podcastCover.pathSegments.last),
        );
        await podcastFile.setLastModified(DateTime.utc(2025));
        expect(await listed(null), podcastCover);
        expect(
          (await podcastFile.lastModified()).isAfter(DateTime.utc(2025, 2)),
          isTrue,
        );
        expect(await listed(_episode('episode.png')), episodeCover);
        expect(await listed(_episode('page.png')), podcastCover);
        expect(await listed(_episode('missing.png')), podcastCover);
      },
      () => MockClient((request) async {
        requests++;
        return http.Response.bytes(
          bodies[request.url.pathSegments.single]!,
          200,
        );
      }),
    );
    expect(requests, 3);
  });

  test('an episode image is its own only when valid and not the podcast '
      'cover', () {
    const cover = 'https://podcast.example/cover.png';
    const own = 'https://podcast.example/own.png';
    const podcast = Podcast(
      id: 1,
      feedUrl: 'https://podcast.example/feed.xml',
      title: 'Podcast',
      imageUrl: ' $cover ',
    );
    Episode episode(String? image) => Episode(
      id: 1,
      podcastId: 1,
      title: 'Episode',
      enclosureUrl: 'https://podcast.example/1.mp3',
      imageUrl: image,
    );
    for (final image in [
      null,
      '',
      ' ',
      'own.png',
      'ftp://podcast.example/own.png',
      cover,
      ' $cover',
    ]) {
      expect(ownCoverUrl(episode(image), podcast), isNull, reason: image);
    }
    expect(ownCoverUrl(episode(' $own '), podcast), own);
    expect(ownCoverUrl(episode(cover), null), cover);
  });

  test('a cover download stops at an error status or past 16 MiB', () async {
    final cache = await coverCache(binding);
    const limit = 16 << 20;
    const chunk = 64 << 10;
    final sent = <String, int>{};
    Stream<List<int>> body(String name, int size) async* {
      for (var left = size; left > 0; left -= chunk) {
        final length = left < chunk ? left : chunk;
        sent[name] = (sent[name] ?? 0) + length;
        yield Uint8List(length);
      }
    }

    final client = _ClosingClient(
      MockClient.streaming((request, _) async {
        final name = request.url.pathSegments.single;
        return switch (name) {
          'limit.png' => http.StreamedResponse(
            body(name, limit),
            200,
            contentLength: limit,
          ),
          'over.png' => http.StreamedResponse(body(name, limit + 1), 200),
          'huge.png' => http.StreamedResponse(
            body(name, limit + 4 * chunk),
            200,
          ),
          'declared.png' => http.StreamedResponse(
            body(name, limit + 1),
            200,
            contentLength: limit + 1,
          ),
          _ => http.StreamedResponse(body(name, limit), 404),
        };
      }),
    );
    await http.runWithClient(() async {
      Future<File?> prefetch(String name) =>
          CoverImage.prefetch('https://podcast.example/$name');
      expect(await prefetch('limit.png'), isNotNull);
      expect(await prefetch('over.png'), isNull);
      expect(await prefetch('huge.png'), isNull);
      expect(await prefetch('declared.png'), isNull);
      expect(await prefetch('missing.png'), isNull);
    }, () => client);
    expect(await cache.list().length, 1);
    expect(sent['huge.png'], lessThanOrEqualTo(limit + 2 * chunk));
    expect(sent['declared.png'], isNull);
    expect(sent['missing.png'], isNull);
    expect(client.closed, 5);
  });

  test('prefetch ignores an address that the HTTP client rejects', () async {
    await coverCache(binding);
    await http.runWithClient(
      () => CoverImage.prefetch('https:///cover.png'),
      () => MockClient((_) => throw ArgumentError('No host specified')),
    );
  });

  for (final prefetchFirst in [true, false]) {
    test('a prefetch and a display that overlap share one request, '
        '${prefetchFirst ? 'prefetch' : 'display'} first', () async {
      final cache = await coverCache(binding);
      final bytes = await _coverBytes();
      final cover = CoverImage('https://podcast.example/$prefetchFirst.png');
      addTearDown(cover.evict);
      final requested = Completer<void>();
      final answer = Completer<http.Response>();
      var requests = 0;
      await http.runWithClient(
        () async {
          Future<void> prefetch() => CoverImage.prefetch(cover.url);
          final first = prefetchFirst ? prefetch() : _imageSize(cover);
          await requested.future;
          final second = prefetchFirst ? _imageSize(cover) : prefetch();
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(requests, 1);
          answer.complete(http.Response.bytes(bytes, 200));
          await Future.wait([first, second]);
          expect(await _imageSize(cover), const ui.Size.square(192));
        },
        () => MockClient((_) {
          if (++requests == 1) requested.complete();
          return answer.future;
        }),
      );
      expect(await cache.list().length, 1);
    });
  }

  test('a directory thumbnail is shown but not kept on disk', () async {
    final cache = await coverCache(binding);
    final bytes = await _coverBytes();
    const cover = CoverImage(
      'https://directory.example/thumbnail.png',
      persist: false,
    );
    addTearDown(cover.evict);
    await http.runWithClient(
      () async => expect(await _imageSize(cover), const ui.Size.square(192)),
      () => MockClient((_) async => http.Response.bytes(bytes, 200)),
    );
    expect(await cache.list().length, 0);
  });

  test('an episode thumbnail comes from the server and stays on disk for the '
      'episodes that share its image', () async {
    final cache = await coverCache(binding);
    final bytes = await _coverBytes();
    final api = _ThumbnailApi(bytes);
    const url = 'https://podcast.example/own.png';
    final thumbnail = EpisodeThumbnail(api, 7, url);
    addTearDown(thumbnail.evict);
    final downloads = <Uri>[];
    await http.runWithClient(
      () async {
        expect(await _imageSize(thumbnail), const ui.Size.square(192));
        await thumbnail.evict();
        expect(
          await _imageSize(EpisodeThumbnail(api, 8, url)),
          const ui.Size.square(192),
        );
        await CoverImage.prefetch(url);
      },
      () => MockClient((request) async {
        downloads.add(request.url);
        return http.Response.bytes(bytes, 200);
      }),
    );
    expect(api.requests, [(7, url)]);
    expect(downloads, [Uri.parse(url)]);
    expect(await cache.list().length, 2);
  });

  test('a prefetched cover can be displayed offline', () async {
    await coverCache(binding);
    final bytes = await _coverBytes();
    const cover = CoverImage('https://podcast.example/offline-episode.png');
    addTearDown(cover.evict);
    await http.runWithClient(
      () => CoverImage.prefetch(cover.url),
      () => MockClient((_) async => http.Response.bytes(bytes, 200)),
    );
    await http.runWithClient(
      () async => expect(await _imageSize(cover), const ui.Size.square(192)),
      () => MockClient((_) async => throw const SocketException('Offline')),
    );
  });

  test(
    'each cover decodes at the requested size and can load again offline',
    () async {
      final cache = await coverCache(binding);
      final bytes = await _coverBytes();
      var requests = 0;
      await http.runWithClient(
        () async {
          const cover = CoverImage('https://podcast.example/cached-cover.png');
          final thumbnail = ResizeImage(
            cover,
            width: 52,
            height: 52,
            policy: ResizeImagePolicy.fit,
          );
          final playerCover = ResizeImage(
            cover,
            width: 104,
            height: 104,
            policy: ResizeImagePolicy.fit,
          );
          addTearDown(() async {
            await thumbnail.evict();
            await playerCover.evict();
          });
          expect(await _imageSize(thumbnail), const ui.Size.square(52));
          expect(await _imageSize(playerCover), const ui.Size.square(104));
          expect(requests, 1);
          expect(await cache.list().length, 1);
        },
        () => MockClient((_) async {
          requests++;
          if (requests > 1) throw const SocketException('Offline');
          return http.Response.bytes(bytes, 200);
        }),
      );
    },
  );

  test('a cover for a denser screen keeps its own pixels and reports their '
      'scale', () async {
    await coverCache(binding);
    final bytes = await _coverBytes();
    const dense = CoverImage(
      'https://podcast.example/dense-cover.png',
      scale: 2,
    );
    expect(dense, isNot(CoverImage(dense.url)));
    final cover = dense.resized(400, 2);
    addTearDown(cover.evict);
    await http.runWithClient(
      () async => expect(await _decoded(cover), (
        size: const ui.Size.square(192),
        scale: 2.0,
      )),
      () => MockClient((_) async => http.Response.bytes(bytes, 200)),
    );
  });

  test('an enlarged cover fills its room at most to its own pixels and leaves '
      'the image cache once nothing shows it', () async {
    await coverCache(binding);
    final bytes = await _coverBytes(width: 600, height: 300);
    const cover = CoverImage(
      'https://podcast.example/wide-cover.png',
      scale: 2,
    );
    final wide = cover.enlarged(const ui.Size(250, 200), 2);
    final roomy = cover.enlarged(const ui.Size(400, 300), 2);
    await http.runWithClient(() async {
      expect(await _decoded(wide), (size: const ui.Size(500, 250), scale: 2.0));
      expect(await _decoded(roomy), (
        size: const ui.Size(600, 300),
        scale: 2.0,
      ));
    }, () => MockClient((_) async => http.Response.bytes(bytes, 200)));
    for (final image in [wide, roomy]) {
      final key = await image.obtainKey(ImageConfiguration.empty);
      expect(
        PaintingBinding.instance.imageCache.statusForKey(key).untracked,
        isTrue,
      );
    }
  });

  test('the image cache clears while an enlarged cover nobody shows still '
      'loads', () async {
    final zoom = const CoverImage('https://podcast.example/pending-zoom.png')
        .enlarged(const ui.Size(300, 200), 1);
    final cache = PaintingBinding.instance.imageCache;
    cache.putIfAbsent(
      await zoom.obtainKey(ImageConfiguration.empty),
      () => OneFrameImageStreamCompleter(Completer<ImageInfo>().future),
    );
    final listener = ImageStreamListener((_, _) {});
    zoom.resolve(ImageConfiguration.empty)
      ..addListener(listener)
      ..removeListener(listener);
    cache.clear();
    expect(cache.pendingImageCount, 0);
  });

  test(
    'cover cache evicts the oldest files until 4 MB below its limit',
    () async {
      final cache = await coverCache(binding);
      final bytes = await _coverBytes();
      final oldest = await _cachedFile(cache, 'oldest', 2 << 20, 2023);
      final older = await _cachedFile(cache, 'older', 3 << 20, 2024);
      final newer = await _cachedFile(cache, 'newer', 59 << 20, 2025);

      const cover = CoverImage('https://podcast.example/new-cover.png');
      addTearDown(cover.evict);
      await http.runWithClient(
        () async => expect(await _imageSize(cover), const ui.Size.square(192)),
        () => MockClient((_) async => http.Response.bytes(bytes, 200)),
      );

      expect(await oldest.exists(), isFalse);
      expect(await older.exists(), isFalse);
      expect(await newer.exists(), isTrue);
      expect(await cache.list().length, 2);
    },
  );

  test('saves add to the listed size and list the cache again near its '
      'limit', () async {
    final cache = await coverCache(binding);
    final bytes = await _coverBytes();
    final filler = await _cachedFile(
      cache,
      'filler',
      (64 << 20) - 5 * bytes.length ~/ 2,
      2020,
    );
    Future<void> save(String name) async {
      final cover = CoverImage('https://podcast.example/$name.png');
      addTearDown(cover.evict);
      await http.runWithClient(
        () => _imageSize(cover),
        () => MockClient((_) async => http.Response.bytes(bytes, 200)),
      );
    }

    await save('a');
    final unseen = await _cachedFile(cache, 'unseen', 10 << 20, 2021);
    await save('b');
    expect(await filler.exists(), isTrue);
    await save('c');
    expect(await filler.exists(), isFalse);
    expect(await unseen.exists(), isTrue);
  });
}

Future<File> _cachedFile(
  Directory cache,
  String name,
  int size,
  int year,
) async {
  final file = File(path.join(cache.path, '$name.img'));
  final handle = await file.open(mode: FileMode.write);
  try {
    await handle.truncate(size);
  } finally {
    await handle.close();
  }
  await file.setLastModified(DateTime.utc(year));
  return file;
}

const _podcast = Podcast(
  id: 1,
  feedUrl: 'https://podcast.example/feed.xml',
  title: 'Podcast',
  imageUrl: 'https://podcast.example/podcast.png',
);

Episode _episode(String cover) => Episode(
  id: 1,
  podcastId: 1,
  title: 'Episode',
  enclosureUrl: 'https://podcast.example/1.mp3',
  imageUrl: 'https://podcast.example/$cover',
);

class _ClosingClient extends http.BaseClient {
  _ClosingClient(this._inner);

  final http.Client _inner;
  var closed = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() => closed++;
}

class _ThumbnailApi implements ApiClient {
  _ThumbnailApi(this.bytes);

  final Uint8List bytes;
  final requests = <(int, String)>[];

  @override
  Future<Uint8List> episodeThumbnail(
    int episodeId,
    String imageUrl, {
    Duration? timeout,
  }) async {
    requests.add((episodeId, imageUrl));
    return bytes;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<Uint8List> _coverBytes({int width = 192, int height = 192}) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawPaint(ui.Paint()..color = const ui.Color(0xff383838));
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final bitmap = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  image.dispose();
  picture.dispose();
  return bitmap.buffer.asUint8List();
}

Future<ui.Size> _imageSize(ImageProvider provider) async =>
    (await _decoded(provider)).size;

Future<({ui.Size size, double scale})> _decoded(ImageProvider provider) async {
  final stream = provider.resolve(ImageConfiguration.empty);
  final decoded = Completer<({ui.Size size, double scale})>();
  final listener = ImageStreamListener((info, _) {
    decoded.complete((
      size: ui.Size(info.image.width.toDouble(), info.image.height.toDouble()),
      scale: info.scale,
    ));
    info.dispose();
  }, onError: decoded.completeError);
  stream.addListener(listener);
  try {
    return await decoded.future;
  } finally {
    stream.removeListener(listener);
  }
}

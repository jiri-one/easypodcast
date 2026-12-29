import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easypodcast/data/feed_library.dart';
import 'package:flutter_test/flutter_test.dart';

Future<String> serve(void Function(HttpRequest) handle) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(handle);
  return 'http://127.0.0.1:${server.port}';
}

void send(HttpRequest request, String body) {
  request.response.add(utf8.encode(body));
  request.response.close();
}

Matcher failsWith(FeedErrorKind kind) => throwsA(
  isA<FeedLibraryException>()
      .having((e) => e.kind, 'kind', kind)
      .having((e) => e.message, 'message', isNotEmpty),
);

void main() {
  const library = FeedLibrary();

  test('normalizes addresses and Czech search terms', () async {
    expect(
      await library.normalizeUrl(' HTTPS://STUDIO.invalid:443/Case?q=Č#part '),
      'https://studio.invalid/Case?q=Č',
    );
    expect(
      await library.normalizeTexts(['ÚTERÝ 🌊', 'Příliš žluťoučký kůň', '']),
      ['utery 🌊', 'prilis zlutoucky kun', ''],
    );
  });

  test(
    'fetch returns the parsed feed, nullable fields and validators',
    () async {
      const modified = 'Thu, 26 Nov 2026 09:15:00 GMT';
      final base = await serve((request) {
        expect(
          request.headers.value(HttpHeaders.userAgentHeader),
          'EasyPodcast (+https://github.com/jiri-one/easypodcast)',
        );
        if (request.headers.value(HttpHeaders.ifNoneMatchHeader) == '"v1"') {
          expect(
            request.headers.value(HttpHeaders.ifModifiedSinceHeader),
            modified,
          );
          request.response.statusCode = HttpStatus.notModified;
          request.response.close();
          return;
        }
        request.response.headers
          ..set(HttpHeaders.etagHeader, '"v1"')
          ..set(HttpHeaders.lastModifiedHeader, modified);
        send(request, '''
        <rss xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel>
          <title>Příběhy 🦉</title><link>/show</link>
          <description>Ze studia</description><itunes:author>Jiřina</itunes:author>
          <itunes:image href="/podcast.jpg"/>
          <item><guid>pták 🪶</guid><title>Ptačí zpěv</title><pubDate>$modified</pubDate>
            <description><![CDATA[<p>Řeka 🌊</p>]]></description><link>notes</link>
            <itunes:image href="/owl.jpg"/><itunes:duration>1:23</itunes:duration>
            <enclosure url="owl.mp3" type="audio/mpeg" length="12345"/>
          </item>
          <item><title>Další</title><enclosure url="/next.mp3"/></item>
          <item><title>Bez zvuku</title></item>
        </channel></rss>''');
      });
      final url = '$base/feeds/list';
      final result = await library.fetch(url);
      expect(result.url, url);
      expect(result.etag, '"v1"');
      expect(result.lastModified, modified);
      final document = result.document!;
      expect(document.title, 'Příběhy 🦉');
      expect(document.author, 'Jiřina');
      expect(document.description, 'Ze studia');
      expect(document.link, '$base/show');
      expect(document.imageUrl, '$base/podcast.jpg');
      expect(document.episodes, hasLength(2));
      final fingerprint = document.episodes.first.fingerprint;
      expect(fingerprint, matches(RegExp(r'^[0-9a-f]{16}$')));
      expect(document.episodes.first, (
        fingerprint: fingerprint,
        guid: 'pták 🪶',
        title: 'Ptačí zpěv',
        publishedAt: DateTime.utc(2026, 11, 26, 9, 15).millisecondsSinceEpoch,
        durationS: 83,
        enclosureUrl: '$base/feeds/owl.mp3',
        enclosureType: 'audio/mpeg',
        enclosureLength: 12345,
        link: '$base/feeds/notes',
        imageUrl: '$base/owl.jpg',
        description: 'Řeka 🌊',
        searchTitle: 'ptaci zpev',
        searchDescription: 'reka 🌊',
      ));
      final other = document.episodes.last;
      expect(other.guid, '');
      expect(other.publishedAt, isNull);
      expect(other.durationS, isNull);
      expect(other.enclosureType, isNull);
      expect(other.enclosureLength, isNull);
      expect(other.link, isNull);
      expect(other.imageUrl, isNull);
      final unchanged = await library.fetch(
        url,
        etag: result.etag,
        lastModified: result.lastModified,
      );
      expect(unchanged, (
        url: url,
        etag: '"v1"',
        lastModified: modified,
        document: null,
      ));
    },
  );

  test('only leading permanent redirects change the feed address', () async {
    final base = await serve((request) {
      final path = request.uri.path;
      if (path == '/final') {
        send(request, '<rss><channel><title>List</title></channel></rss>');
        return;
      }
      final (status, target) = switch (path) {
        '/first' => (301, '/temporary'),
        '/temporary' => (302, '/moved'),
        _ => (308, '/final'),
      };
      request.response.statusCode = status;
      request.response.headers.set(HttpHeaders.locationHeader, target);
      request.response.close();
    });
    for (final (source, canonical) in [
      ('first', 'temporary'),
      ('temporary', 'temporary'),
      ('moved', 'final'),
    ]) {
      final result = await library.fetch('$base/$source');
      expect(result.url, '$base/$canonical');
      expect(result.document!.episodes, isEmpty);
      expect(result.document!.imageUrl, isNull);
      expect(result.document!.link, isNull);
    }
  });

  test(
    'matches by address and carries ambiguous GUID hashes forward',
    () async {
      final date = DateTime.utc(
        2026,
        12,
        1,
        0,
        0,
        0,
        123,
      ).millisecondsSinceEpoch;
      final matches = await library.match(
        existing: [(id: 42, guid: 'old', enclosureUrl: 'a')],
        ambiguous: [],
        incoming: [
          (guid: '', enclosureUrl: 'a', publishedAt: null),
          (guid: 'dup', enclosureUrl: 'b', publishedAt: date),
          (guid: 'dup', enclosureUrl: 'c', publishedAt: null),
          (guid: 'dup', enclosureUrl: 'c', publishedAt: null),
        ],
      );
      expect(matches.episodes, [
        (index: 0, id: 42, guid: 'old', estimatedPublication: date),
        (index: 1, id: null, guid: '', estimatedPublication: null),
        (index: 2, id: null, guid: '', estimatedPublication: date),
      ]);
      expect(matches.ambiguous, [
        '9eb6203435cb3e0033f544e3bf6f1b74b138c765fc489a38a092e8f7adbd9638',
      ]);
      final again = await library.match(
        existing: [(id: 43, guid: '', enclosureUrl: 'b')],
        ambiguous: matches.ambiguous,
        incoming: [(guid: 'dup', enclosureUrl: 'b', publishedAt: date)],
      );
      expect(again.ambiguous, isEmpty);
      expect(again.episodes.single.id, 43);
      expect(again.episodes.single.guid, '');
    },
  );

  test(
    'directory search merges matches and tolerates a failed fallback',
    () async {
      final base = await serve((request) {
        if (request.uri.path == '/apple') {
          expect(request.uri.queryParameters['term'], 'Řeka 🌊');
          send(
            request,
            '{"results":[{"collectionName":"Tea","feedUrl":"https://example.invalid/a"}]}',
          );
        } else if (request.uri.path == '/youradio') {
          expect(request.uri.queryParameters['search'], 'Řeka 🌊');
          send(
            request,
            '[{"headline":"Řeka 🌊","rss_feed_url":"https://example.invalid/b","source":"Studio","image_square_url":"https://example.invalid/b.jpg"}]',
          );
        } else {
          request.response.statusCode = 503;
          request.response.close();
        }
      });
      Future<List<FeedDirectoryPodcast>> search([String? fallback]) =>
          library.searchDirectory(
            'Řeka 🌊',
            appleUrl: '$base/apple',
            youradioUrl: fallback,
          );
      const apple = (
        title: 'Tea',
        feedUrl: 'https://example.invalid/a',
        author: '',
        imageUrl: null,
      );
      expect(await search(), [apple]);
      expect(await search('$base/missing'), [apple]);
      expect(await search('$base/youradio'), [
        (
          title: 'Řeka 🌊',
          feedUrl: 'https://example.invalid/b',
          author: 'Studio',
          imageUrl: 'https://example.invalid/b.jpg',
        ),
        apple,
      ]);
    },
  );

  test('OPML preserves Czech text, emoji, links and feed order', () async {
    const first = 'https://example.invalid/řeka?x=1&y=2';
    const second = 'https://example.invalid/🌊';
    final opml = await library.exportOpml([
      (
        title: 'Příběhy & Řeka 🌊',
        feedUrl: first,
        link: 'https://example.invalid/show',
      ),
      (title: 'Další', feedUrl: second, link: null),
    ]);
    expect(opml, contains('Příběhy &amp; Řeka 🌊'));
    expect(opml, contains('htmlUrl="https://example.invalid/show"'));
    expect(await library.parseOpml(opml), [first, second]);
  });

  test('thumbnail returns JPEG bytes and reuses the process cache', () async {
    var requests = 0;
    final base = await serve((request) {
      requests++;
      request.response.add(
        base64Decode('R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAkQBADs='),
      );
      request.response.close();
    });
    final jpeg = await library.thumbnail('$base/cover.gif');
    expect(jpeg.take(2), [0xff, 0xd8]);
    expect(jpeg.skip(jpeg.length - 2), [0xff, 0xd9]);
    expect(await library.thumbnail('$base/cover.gif'), jpeg);
    expect(requests, 1);
  });

  test('distinguishes feed, connection and request errors', () async {
    final base = await serve((request) => send(request, 'unusable'));
    await expectLater(library.fetch(base), failsWith(FeedErrorKind.feed));
    await expectLater(
      library.normalizeUrl('file:///test'),
      failsWith(FeedErrorKind.feed),
    );
    await expectLater(
      library.parseOpml('<broken>'),
      failsWith(FeedErrorKind.feed),
    );
    final closed = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final url = 'http://127.0.0.1:${closed.port}';
    await closed.close(force: true);
    await expectLater(library.fetch(url), failsWith(FeedErrorKind.connection));
    await expectLater(
      library.thumbnail(url),
      failsWith(FeedErrorKind.connection),
    );
    await expectLater(
      library.match(existing: [], ambiguous: ['bad'], incoming: []),
      failsWith(FeedErrorKind.internal),
    );
  });

  test(
    'cancel interrupts concurrent fetches and later calls still work',
    () async {
      var requests = 0;
      final started = Completer<void>();
      final base = await serve((request) {
        if (request.uri.path == '/later') {
          send(request, '<rss><channel><title>Later</title></channel></rss>');
        } else if (++requests == 4) {
          started.complete();
        }
      });
      addTearDown(library.cancel);
      final calls = [
        for (var i = 0; i < 4; i++)
          expectLater(
            library.fetch('$base/$i'),
            failsWith(FeedErrorKind.connection),
          ),
      ];
      await started.future.timeout(const Duration(seconds: 5));
      library.cancel();
      await Future.wait(calls).timeout(const Duration(seconds: 5));
      expect((await library.fetch('$base/later')).document!.title, 'Later');
    },
  );

  test('the test isolate ticks while a large feed is processed', () async {
    const size = 10000;
    final xml = StringBuffer('<rss><channel><title>Příběhy</title>');
    for (var i = 0; i < size; i++) {
      xml.write(
        '<item><title>Číslo $i 🌊</title><enclosure url="/$i.mp3"/></item>',
      );
    }
    xml.write('</channel></rss>');
    final body = xml.toString();
    var ticks = 0;
    final base = await serve((request) {
      send(request, body);
      ticks = 0;
    });
    final timer = Timer.periodic(
      const Duration(milliseconds: 2),
      (_) => ticks++,
    );
    addTearDown(timer.cancel);
    final episodes = (await library.fetch(base)).document!.episodes;
    expect(episodes, hasLength(size));
    expect(episodes.last.searchTitle, 'cislo 9999 🌊');
    expect(ticks, greaterThan(1));
  });
}

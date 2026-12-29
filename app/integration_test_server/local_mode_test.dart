import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/data/feed_library.dart';
import 'package:easypodcast/data/http_api_client.dart';
import 'package:easypodcast/data/local_api_client.dart';
import 'package:easypodcast/data/local_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../test/data/local_test_support.dart';
import 'support.dart';

typedef _Item = (String, String, String, int?);

String _rss(List<_Item> items) =>
    '''
<rss xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel>
<title>Parity studio</title><link>/home</link><description>Notes</description>
<itunes:author>Studio</itunes:author><itunes:image href="/cover"/>
${items.map((item) {
      final (guid, address, title, day) = item;
      final date = day == null ? '' : '<pubDate>${HttpDate.format(DateTime.utc(2025, 1, day))}</pubDate>';
      final enclosure = address.isEmpty ? '' : '<enclosure url="/audio/$address" length="12345" type="audio/mpeg"/>';
      return '''<item><title>$title</title><guid>$guid</guid>$date
    <link>/page/$address</link><itunes:image href="/picture/$address"/>
    <description><![CDATA[<p>Žlutá řeka $title <a href="https://example.invalid/$address">notes</a></p>]]></description>
    <itunes:duration>1:23</itunes:duration>
    $enclosure</item>''';
    }).join()}
</channel></rss>''';

class _Parity {
  _Parity(this.base, this.wire, this.http, this.store, this.local);

  final String base;
  final WireClient wire;
  final HttpApiClient http;
  final LocalStore store;
  final LocalApiClient local;
  final shows = <int, int>{};
  final ids = <int, int>{};
  final redirects = <String, (int, String)>{};
  final prefix = '/${DateTime.now().microsecondsSinceEpoch}';
  String body = '';
  String? tag;
  var notModified = 0;
  var status = 200;

  String url(String name) => '$base$prefix/$name';

  void serve(HttpRequest r) {
    final name = r.uri.pathSegments.last;
    if (redirects[name] case (final code, final target)) {
      r.response.redirect(Uri.parse(url(target)), status: code);
      return;
    }
    if (name == 'bad' || status != 200) {
      r.response.statusCode = name == 'bad' ? 404 : status;
    } else if (tag != null && r.headers.value('if-none-match') == tag) {
      r.response.statusCode = 304;
      notModified++;
    } else {
      if (tag != null) r.response.headers.set('ETag', tag!);
      r.response.add(utf8.encode(body));
    }
    r.response.close();
  }

  void pair(Map<int, int> mapping, int server, int device) {
    expect(mapping.putIfAbsent(server, () => device), device);
    expect(mapping.values.toSet(), hasLength(mapping.length));
  }

  Future<int> subscribe(String name) async {
    final remote = await http.subscribe(url(name));
    final device = await local.subscribe(url(name));
    pair(shows, remote.id, device.id);
    await compare();
    return remote.id;
  }

  Future<void> refresh(int id, [List<_Item>? items]) async {
    if (items != null) body = _rss(items);
    await http.refreshPodcast(id);
    await local.refreshPodcast(shows[id]!);
    await compare();
  }

  Future<void> unsubscribe(int id) async {
    await http.unsubscribe(id);
    await local.unsubscribe(shows[id]!);
    await compare();
  }

  Future<void> compare() async {
    final remote = (await http.podcasts())!.value
        .where((p) => p.feedUrl.startsWith('$base$prefix/'))
        .toList();
    final device = (await local.podcasts())!.value;
    expect(device.length, remote.length);
    for (final (i, p) in remote.indexed) {
      final q = device[i];
      pair(shows, p.id, q.id);
      Object fields(Podcast x) => (
        x.feedUrl,
        x.title,
        x.author,
        x.description,
        x.imageUrl,
        x.link,
        x.subscribed,
        x.showInNewEpisodes,
        x.episodeCount,
        x.playedCount,
        x.episodesVersion,
        x.lastSuccessAt != null,
        x.lastError,
      );
      expect(fields(q), fields(p), reason: body);
      final a = (await http.episodes(p.id))!.value;
      final raw = wire.last.json as List;
      final b = (await local.episodes(q.id))!.value;
      expect(b.length, a.length);
      for (final (index, e) in a.indexed) {
        final f = b[index];
        pair(ids, e.id, f.id);
        Object fields(Episode item) => (
          item.title,
          item.publishedAt,
          item.durationS,
          item.enclosureUrl,
          item.enclosureLength,
          item.imageUrl,
          item.removedFromFeed,
        );
        expect(fields(f), fields(e), reason: body);
        expect(f.podcastId, shows[e.podcastId]);
        final row = (await store.db.query(
          'local_episodes',
          columns: ['guid', 'link', 'enclosure_type'],
          where: 'id = ?',
          whereArgs: [f.id],
        )).single;
        for (final key in row.keys) {
          expect(row[key], raw[index][key], reason: key);
        }
        final first = await http.episode(e.id);
        final second = await local.episode(f.id);
        expect(second.description, first.description);
        expect(fields(second.episode), fields(first.episode));
      }
    }
  }

  Future<void> search(int id) async {
    for (final played in [null, true, false]) {
      for (final query in ['studio', 'CAJ\u2003reka', 'řeka', 'čaj']) {
        final podcast = await http.searchPodcast(id, query, played: played);
        expect(
          await local.searchPodcast(shows[id]!, query, played: played),
          podcast.map((e) => ids[e]),
        );
        final all = await http.searchAll(query, played: played);
        expect(
          await local.searchAll(query, played: played),
          all.where(ids.containsKey).map((e) => ids[e]),
        );
      }
    }
  }
}

void main() {
  setUpAll(sqfliteFfiInit);
  late _Parity pair;
  late HttpApiClient http;
  late LocalApiClient local;
  late LocalStore store;
  setUp(() async {
    final wire = WireClient('local parity');
    addTearDown(wire.close);
    http = HttpApiClient(client: wire);
    await http.login(
      serverUrl: serverUrl,
      username: username,
      password: password,
      deviceName: 'Parity',
    );
    addTearDown(http.logout);
    store = await openTestStore();
    addTearDown(store.db.close);
    local = LocalApiClient(store);
    final base = await serve((request) => pair.serve(request));
    pair = _Parity(base, wire, http, store, local);
    addTearDown(() async {
      for (final id in pair.shows.keys) {
        await http.unsubscribe(id);
      }
    });
  });

  test(
    'preview follows episode order and leaves missing dates blank',
    () async {
      pair.body = _rss([
        ('a', '1', 'Start', 1),
        ('b', '2', 'Extra', null),
        ('c', '3', 'Čaj', 4),
        ('d', '4', 'News', 2),
        ('e', '5', 'Radio', 5),
        ('f', '6', 'Studio', 3),
      ]);
      final url = pair.url('preview');
      final remote = await http.previewPodcast(url);
      final device = await local.previewPodcast(url);
      expect(device.description, remote.description);
      expect(device.link, remote.link);
      expect(device.episodeCount, remote.episodeCount);
      expect(device.episodes, remote.episodes);
      expect(remote.episodeCount, 6);
      expect(remote.episodes.map((e) => e.title), [
        'Radio',
        'Extra',
        'Čaj',
        'Studio',
        'News',
      ]);
      expect(remote.episodes[1].publishedAt, isNull);
      final id = await pair.subscribe('preview');
      final list = (await http.episodes(id))!.value;
      expect(remote.episodes, [
        for (final e in list.take(5))
          (title: e.title, publishedAt: e.publishedAt, durationS: e.durationS),
      ]);
    },
  );

  test('matching identities, dates, redirects, failures, state and OPML', () async {
    const initial = <_Item>[
      ('a', '1', 'Čaj', 4),
      ('', '2', 'Studio', null),
      ('b', '3', 'News', 4),
      ('dup', '4', 'Čaj zrána', 2),
      ('dup', '5', 'Čaj večer', null),
      ('dup', '5', 'Duplicate', null),
      ('c', '1', 'Other', null),
    ];
    pair.body = _rss(initial);
    pair.tag = '"first"';
    final id = await pair.subscribe('show');
    await pair.refresh(id);
    expect(pair.notModified, 2);
    pair.tag = null;
    await pair.refresh(id, [
      ('a', 'moved', 'Čaj', 4),
      ('later', '2', 'Studio', null),
      ('', '3', 'News', 4),
      ('dup', '5', 'Late', 2),
      ('dup', '5', 'Late', 2),
      ('a', 'moved', 'Extra', null),
    ]);
    await pair.refresh(id, [
      ('', '1', 'First address', null),
      ('new', '2', 'Reused', null),
    ]);
    await pair.refresh(id, initial.reversed.toList());
    await pair.refresh(id, []);
    await pair.refresh(id, initial);
    pair.redirects['show'] = (302, 'temporary');
    await pair.refresh(id);
    pair.redirects['show'] = (301, 'new');
    await pair.refresh(id);
    pair.status = 503;
    await pair.refresh(id);
    pair.status = 200;
    pair.body = 'unusable';
    await pair.refresh(id);
    for (final client in [http, local]) {
      await expectLater(
        client.subscribe(pair.url('invalid')),
        throwsA(isA<ApiException>().having((e) => e.statusCode, 'status', 422)),
      );
    }
    await pair.refresh(id, initial);
    await pair.unsubscribe(id);
    expect(await pair.subscribe('show'), id);
    for (final show in [false, true]) {
      await http.setShowInNewEpisodes(id, show);
      await local.setShowInNewEpisodes(pair.shows[id]!, show);
      await pair.compare();
    }
    final episodes = (await http.episodes(id))!.value;
    final oldQueue = (await http.fetchState())!.value.queue;
    final stamp = stampAfter(oldQueue?.updatedAt ?? oldestTime, nowUtc());
    QueueState queue(List<int> ids, DateTime at) =>
        QueueState(episodeIds: ids, updatedAt: at);
    addTearDown(() async {
      await http.pushState(
        queue: queue(oldQueue?.episodeIds ?? [], stampAfter(stamp, nowUtc())),
      );
    });
    final first = episodes.first.id;
    await http.pushState(queue: queue([first], stamp));
    await store.writeStates([], queue: queue([pair.ids[first]!], stamp));
    await pair.compare();
    await pair.unsubscribe(id);
    expect(await pair.subscribe('new'), id);
    List<EpisodeState> states(int episode) => [
      EpisodeState(
        episodeId: episode,
        positionMs: 0,
        status: EpisodeStatus.played,
        updatedAt: stamp,
      ),
    ];
    await http.pushState(episodes: states(first));
    await store.writeStates(states(pair.ids[first]!));
    await pair.compare();
    await pair.search(id);
    await pair.unsubscribe(id);
    expect(await pair.subscribe('show'), id);
    final opml =
        '<opml><body>${['show', 'other', 'bad'].map((name) => '<outline xmlUrl="${pair.url(name)}"/>').join()}</body></opml>';
    final remote = await http.importOpml(opml);
    final device = await local.importOpml(opml);
    expect((device.added, device.existing), (remote.added, remote.existing));
    expect(device.failed, remote.failed);
    await pair.compare();
    final exported = await http.exportOpml();
    final ours = await local.exportOpml();
    const feeds = FeedLibrary();
    final urls = (await feeds.parseOpml(exported))
        .where((url) => url.startsWith(pair.base));
    expect(await feeds.parseOpml(ours), urls);
    for (final outline
        in ours.split('\n').where((line) => line.contains('xmlUrl='))) {
      expect(exported, contains(outline));
    }
    expect((await http.importOpml(ours)).existing, 2);
    expect((await local.importOpml(ours)).existing, 2);
    await pair.compare();
    pair.redirects['new'] = (308, 'other');
    await pair.refresh(id);
  });

  for (final seed in [7, 42, 5081]) {
    test('feed edits preserve the server ID mapping (seed $seed)', () async {
      final random = Random(seed);
      String guid() => 'g${random.nextInt(8)}';
      String address() => 'a${random.nextInt(10)}';
      _Item next(int i) =>
          (guid(), address(), 'Story $i', random.nextInt(4) + 1);
      final items = List.generate(6, next);
      final removed = <_Item>[];
      pair.body = _rss(items);
      final id = await pair.subscribe('random-$seed');
      for (var i = 0; i < 50; i++) {
        if (items.isEmpty) items.add(next(i));
        final index = random.nextInt(items.length);
        final (g, a, title, date) = items[index];
        switch (random.nextInt(11)) {
          case 0:
            items.add(next(i));
          case 1:
            removed.add(items.removeAt(index));
          case 2:
            items.add(removed.isEmpty ? next(i) : removed.removeLast());
          case 3:
            items.shuffle(random);
          case 4:
            items[index] = (g, a, 'Edit $i', date);
          case 5:
            items[index] = (guid(), a, title, date);
          case 6:
            items[index] = ('', a, title, date);
          case 7:
            items[index] = (g, address(), title, date);
          case 8:
            items.add((g, address(), 'Repeat $i', date));
          case 9:
            items[index] = (g, a, title, null);
          case 10:
            items[index] = (g, '', title, date);
        }
        await pair.refresh(id, items);
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/core/settings.dart';
import 'package:easypodcast/data/local_api_client.dart';
import 'package:easypodcast/data/local_catalogue.dart';
import 'package:easypodcast/data/local_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'local_test_support.dart';

Matcher status(int code) =>
    throwsA(isA<ApiException>().having((e) => e.statusCode, 'status', code));
final offline = throwsA(isA<OfflineException>());

Future<void> waitForPass(LocalApiClient api) =>
    until(() async => !(await api.refreshStatus()).running);

void main() {
  setUpAll(sqfliteFfiInit);
  late LocalStore store;
  late Database db;
  late LocalApiClient api;
  late DateTime now;
  late ConnectivityResult network;
  late double jitter;
  late String base;
  late void Function(HttpRequest) handle;
  late int requests;

  setUp(() async {
    store = await openTestStore();
    db = store.db;
    addTearDown(db.close);
    now = DateTime.utc(2026, 12, 4);
    jitter = 0.5;
    network = ConnectivityResult.wifi;
    api = LocalApiClient(
      store,
      clock: () => now,
      jitter: () => jitter,
      network: () async => [network],
    );
    requests = 0;
    handle = (r) => send(r, feed());
    base = await serve((r) {
      requests++;
      handle(r);
    });
  });

  Future<Map<String, Object?>> row(int id) async => (await db.query(
    'local_podcasts',
    where: 'id = ?',
    whereArgs: [id],
  )).single;

  Future<void> checkDelay(int id, int failures, Duration expected) async {
    final values = await row(id);
    expect(values['failures'], failures);
    expect(values['next_refresh_at'], now.add(expected).millisecondsSinceEpoch);
  }

  test(
    'subscription, conditional lists, details and retained subscriptions',
    () async {
      final p = await api.subscribe(' $base/a#frag ');
      expect(p.id, greaterThan(1 << 40));
      expect(p.feedUrl, '$base/a');
      expect(p.episodeCount, 1);
      final list = (await api.episodes(p.id))!;
      final id = list.value.single.id;
      expect(id, greaterThan(1 << 40));
      expect((await api.episode(id)).episode.title, 'Čaj');
      expect(await api.episodes(p.id, ifNoneMatch: list.etag), isNull);
      var etag = (await api.podcasts())!.etag;
      expect(await api.podcasts(ifNoneMatch: etag), isNull);
      await api.setShowInNewEpisodes(p.id, false);
      final modified = (await api.podcasts(ifNoneMatch: etag))!;
      expect(modified.value.single.showInNewEpisodes, isFalse);
      etag = modified.etag;
      await api.unsubscribe(p.id);
      expect((await api.podcasts(ifNoneMatch: etag))!.value, isEmpty);
      await store.writeStates(
        [],
        queue: QueueState(episodeIds: [id], updatedAt: now),
      );
      final queued = (await api.podcasts())!;
      expect(queued.value.single.subscribed, isFalse);
      await store.writeStates([
        EpisodeState(
          episodeId: id,
          positionMs: 0,
          status: EpisodeStatus.played,
          updatedAt: now,
        ),
      ], queue: QueueState(episodeIds: [], updatedAt: now));
      expect(
        (await api.podcasts(ifNoneMatch: queued.etag))!
            .value
            .single
            .playedCount,
        1,
      );
      final again = await api.subscribe('$base/a');
      expect(
        (again.id, again.subscribed, again.showInNewEpisodes),
        (p.id, true, false),
      );
      expect(requests, 1);
      await checkDelay(p.id, 0, Duration.zero);
      await api.refreshDue();
      expect(requests, 2);
      await store.clearLibrary('new', local: true);
      final other = LocalApiClient(store);
      final newer = await other.subscribe(base);
      expect(newer.id, greaterThan(p.id));
      expect(
        (await other.episodes(newer.id))!.value.single.id,
        greaterThan(id),
      );
    },
  );

  test('preview reads a fresh feed without saving it', () async {
    handle = (r) => send(
      r,
      feed(
        '<description>Čaj</description><link>/home</link>'
        '<item><title>Ráno</title><enclosure url="/a"/>'
        '<pubDate>Thu, 24 Dec 2026 10:00:00 GMT</pubDate>'
        '<itunes:duration>1:23</itunes:duration></item>'
        '<item><title>Večer</title><enclosure url="/b"/></item>',
      ),
    );
    final before = await dump(db);
    final preview = await api.previewPodcast(base);
    expect(preview.description, 'Čaj');
    expect(preview.link, '$base/home');
    expect(preview.episodeCount, 2);
    expect(preview.episodes, [
      (
        title: 'Ráno',
        publishedAt: DateTime.utc(2026, 12, 24, 10),
        durationS: 83,
      ),
      (title: 'Večer', publishedAt: null, durationS: null),
    ]);
    handle = (r) => send(r, feed(''));
    final empty = await api.previewPodcast(base);
    expect(empty.episodes, isEmpty);
    expect(empty.link, isNull);
    expect(await dump(db), before);
    await api.subscribe(base);
    expect(requests, 3);
  });

  test(
    'missing podcasts and episodes, unusable feeds and connection failures',
    () async {
      await expectLater(api.episode(2), status(404));
      await expectLater(api.episodes(1), status(404));
      await expectLater(api.unsubscribe(3), status(404));
      await expectLater(api.refreshPodcast(4), status(404));
      await expectLater(api.setShowInNewEpisodes(5, true), status(404));
      await expectLater(api.searchPodcast(6, 'ab'), status(404));
      await expectLater(api.subscribe('not a url'), status(422));
      await expectLater(api.previewPodcast('not a url'), status(422));
      handle = (r) => send(r, 'no feed');
      await expectLater(api.subscribe(base), status(422));
      await expectLater(api.previewPodcast(base), status(422));
      final url = await refusedUrl();
      await expectLater(api.subscribe(url), offline);
      await expectLater(api.previewPodcast(url), offline);
      expect((await api.podcasts())!.value, isEmpty);
    },
  );

  test('only a subscription needs a podcast back from a save', () async {
    final show = await api.subscribe(base);
    final catalogue = LocalCatalogue(db, store.meta(MetaKey.serverId)!);
    final result = await catalogue.save(
      podcastId: show.id,
      original: show.feedUrl,
      response: (
        url: show.feedUrl,
        etag: 'fresh',
        lastModified: '',
        bodyHash: '',
        document: null,
      ),
      now: now,
      next: now.add(const Duration(hours: 1)),
    );
    expect(result, isNull);
    expect((await row(show.id))['etag'], 'fresh');
  });

  test('a body hash survives a 304 and changes with the final URL', () async {
    var path = 'first';
    var title = 'One';
    var etag = 'v1';
    handle = (r) {
      if (r.uri.path == '/feed') {
        r.response.redirect(Uri.parse('$base/$path/rss'));
        return;
      }
      if (r.headers.value('if-none-match') == etag) {
        r.response.statusCode = 304;
        r.response.close();
        return;
      }
      r.response.headers.set('ETag', etag);
      send(r, feed('<item><title>$title</title><enclosure url="ep"/></item>'));
    };
    final show = await api.subscribe('$base/feed');
    Future<Object?> hash() async => (await row(show.id))['body_hash'];
    final first = await hash();
    expect(first, isNotEmpty);
    await api.refreshPodcast(show.id);
    expect(await hash(), first);

    etag = 'v2';
    now = now.add(const Duration(hours: 1));
    await LocalApiClient(store, clock: () => now).refreshPodcast(show.id);
    expect(await hash(), first);
    final saved = await row(show.id);
    expect(saved['etag'], 'v2');
    expect(saved['last_success_at'], now.millisecondsSinceEpoch);
    expect(saved['episodes_version'], 1);

    etag = 'v3';
    path = 'second';
    await api.refreshPodcast(show.id);
    final moved = await hash();
    expect(moved, isNot(first));
    final list = (await api.episodes(show.id))!.value;
    expect(
      list.singleWhere((e) => !e.removedFromFeed).enclosureUrl,
      '$base/second/ep',
    );

    etag = 'v4';
    title = 'Two';
    await api.refreshPodcast(show.id);
    expect(await hash(), isNot(moved));
    expect(
      (await api.episodes(show.id))!.value.map((e) => e.title),
      contains('Two'),
    );
  });

  test('matches, archives, reorders and only rewrites changed rows', () async {
    var items = ['one', 'two', 'three'];
    handle = (r) => send(
      r,
      feed(
        [
          for (final item in items)
            '<item><guid>$item</guid><title>$item</title><description>Notes $item</description><enclosure url="/$item"/></item>',
        ].join(),
      ),
    );
    final p = await api.subscribe(base);
    final first = (await api.episodes(p.id))!;
    await db.execute('CREATE TABLE writes (id INTEGER)');
    await db.execute(
      'CREATE TRIGGER edits AFTER UPDATE ON local_episodes BEGIN INSERT INTO writes VALUES (new.id); END',
    );
    await api.refreshPodcast(p.id);
    expect(await api.episodes(p.id, ifNoneMatch: first.etag), isNull);
    items = ['three', 'one', 'two', 'four'];
    await api.refreshPodcast(p.id);
    expect(await db.query('writes'), isEmpty);
    final ordered = (await api.episodes(p.id, ifNoneMatch: first.etag))!.value;
    expect(ordered.map((e) => e.title), items);
    expect(ordered.first.id, first.value.last.id);
    items.removeAt(0);
    await api.refreshPodcast(p.id);
    expect(
      (await api.episode(ordered.first.id)).episode.removedFromFeed,
      isTrue,
    );
    items.add('three');
    await api.refreshPodcast(p.id);
    final detail = await api.episode(ordered.first.id);
    expect(detail.episode.removedFromFeed, isFalse);
    expect(detail.description, 'Notes three');
    expect(await db.query('writes'), [
      for (var i = 0; i < 2; i++) {'id': ordered.first.id},
    ]);
  });

  test(
    'permanent redirects preserve aliases and reject a different owner',
    () async {
      String? target;
      handle = (r) {
        if (target != null && r.uri.path == '/old') {
          r.response.redirect(Uri.parse('$base/$target'), status: 301);
        } else {
          send(r, feed());
        }
      };
      final show = await api.subscribe('$base/old');
      await api.subscribe('$base/other');
      target = 'other';
      await api.refreshPodcast(show.id);
      final conflict = await row(show.id);
      expect(conflict['feed_url'], '$base/old');
      expect(conflict['last_error'], 'feed redirects to another known podcast');
      target = 'new';
      await api.refreshPodcast(show.id);
      expect((await row(show.id))['feed_url'], '$base/new');
      final before = requests;
      for (final path in ['old', 'new']) {
        expect((await api.subscribe('$base/$path')).id, show.id);
      }
      expect(requests, before);
    },
  );

  test('Unicode search, distinct title and description results, filtering before limits', () async {
    handle = (r) => send(
      r,
      feed(
        [
          for (var i = 0; i < 310; i++)
            '<item><title>Žluťoučký $i</title><description>Řeka</description><enclosure url="/$i"/></item>',
        ].join(),
      ),
    );
    final p = await api.subscribe(base);
    final ids = (await api.episodes(p.id))!.value.map((e) => e.id).toList();
    await store.writeStates([
      for (final id in ids.take(205))
        EpisodeState(
          episodeId: id,
          positionMs: 0,
          status: EpisodeStatus.played,
          updatedAt: now,
        ),
    ]);
    await expectLater(api.searchAll(' 😄 '), status(400));
    await expectLater(api.searchPodcast(p.id, ' u '), status(400));
    const query = 'Zlutoucky\u0085\u2003reKa';
    expect(await api.searchPodcast(p.id, query), ids.take(200));
    expect(await api.searchPodcast(p.id, query, played: false), ids.skip(205));
    expect(await api.searchAll('zlutoucky'), isEmpty);
    expect(await api.searchAll(query), ids.reversed.take(100));
    expect(
      await api.searchAll(query, played: true),
      ids.reversed.skip(105).take(100),
    );
    expect(
      await api.searchAll(List.generate(1200, (i) => 'word$i').join(' ')),
      isEmpty,
    );
    await api.unsubscribe(p.id);
    expect(await api.searchAll(query), isEmpty);
    expect(await api.searchPodcast(p.id, query), hasLength(200));
  });

  test('local searches use the first 900 distinct normalized words', () async {
    final words = List.generate(
      900,
      (i) => 'word${i.toString().padLeft(3, '0')}',
    );
    final query = words.join(' ');
    handle = (r) => send(
      r,
      feed(
        '<item><title>News</title><description>$query</description><enclosure url="/a"/></item>',
      ),
    );
    final p = await api.subscribe(base);
    final id = (await api.episodes(p.id))!.value.single.id;
    final missing = "WÓRD000 ${words.take(899).join(' ')} missing";
    expect(await api.searchPodcast(p.id, missing), isEmpty);
    expect(await api.searchAll(missing), isEmpty);
    expect(await api.searchPodcast(p.id, '$query missing'), [id]);
    expect(await api.searchAll('$query missing'), [id]);
  });

  test('directory country, Czech fallback, aliases and errors', () async {
    final seen = <String>[];
    handle = (r) {
      switch (r.uri.path) {
        case '/apple':
          seen.add('apple-${r.uri.queryParameters['country']}');
          send(
            r,
            jsonEncode({
              'results': [
                {'feedUrl': '$base/list', 'collectionName': 'Studio'},
              ],
            }),
          );
        case '/youradio':
          seen.add('youradio');
          send(r, '[{"headline":"News","rss_feed_url":"$base/news"}]');
        default:
          send(r, feed());
      }
    };
    LocalApiClient client(Locale locale) => LocalApiClient(
      store,
      locale: locale,
      appleUrl: '$base/apple',
      youradioUrl: '$base/youradio',
    );
    final p = await api.subscribe('$base/list');
    final cz = client(const Locale('en', 'CZ'));
    expect((await cz.searchDirectory('News')).map((p) => p.subscribed), [
      false,
      true,
    ]);
    await api.unsubscribe(p.id);
    expect(
      (await client(const Locale('cs')).searchDirectory('News'))
          .last
          .subscribed,
      isFalse,
    );
    await client(const Locale('en', 'IE')).searchDirectory('News');
    await client(const Locale('es', '419')).searchDirectory('News');
    expect(seen, [
      'apple-CZ',
      'youradio',
      'apple-null',
      'youradio',
      'apple-IE',
      'apple-null',
    ]);
    await expectLater(cz.searchDirectory('X'), status(400));
    handle = (r) => send(r, 'bad');
    await expectLater(cz.searchDirectory('News'), status(502));
  });

  test(
    'publisher thumbnail checks the address and Android Wi-Fi preference',
    () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await Settings.load();
      final client = LocalApiClient(
        store,
        network: () async => [network],
        settings: settings,
      );
      handle = (r) {
        if (r.uri.path == '/image') {
          r.response.add(
            base64Decode('R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAkQBADs='),
          );
          r.response.close();
        } else {
          send(
            r,
            feed(
              '<item><title>Tea</title><itunes:image href="/image"/><enclosure url="/a"/></item>',
            ),
          );
        }
      };
      final p = await client.subscribe(base);
      final e = (await client.episodes(p.id))!.value.single;
      await expectLater(client.episodeThumbnail(e.id, 'wrong'), status(404));
      network = ConnectivityResult.mobile;
      await expectLater(client.episodeThumbnail(e.id, e.imageUrl!), offline);
      expect(requests, 1);
      settings.downloadOnWifiOnly = false;
      expect((await client.episodeThumbnail(e.id, e.imageUrl!)).take(2), [
        255,
        216,
      ]);
      settings.downloadOnWifiOnly = true;
      network = ConnectivityResult.wifi;
      expect(await client.episodeThumbnail(e.id, e.imageUrl!), isNotEmpty);
    },
  );

  test('OPML starts a seventh subscription and reports failures in input order', () async {
    await expectLater(api.importOpml('broken'), status(400));
    final known = await api.subscribe('$base/known');
    await api.unsubscribe(known.id);
    final gate = Completer<void>();
    handle = (r) async {
      await gate.future;
      send(r, r.uri.path.contains('bad') ? 'broken' : feed());
    };
    final result = api.importOpml(
      '<opml><body>${[
        for (final name in ['bad1', 'a', 'b', 'c', 'bad2', 'd', 'known', 'a']) '<outline xmlUrl="$base/$name"/>',
      ].join()}</body></opml>',
      timeout: const Duration(milliseconds: 1),
    );
    try {
      await until(() async => (await row(known.id))['subscribed'] == 1)
          .timeout(const Duration(seconds: 2));
    } finally {
      gate.complete();
    }
    final imported = await result;
    expect((imported.added, imported.existing), (4, 2));
    expect(imported.failed.map((f) => f.feedUrl), ['$base/bad1', '$base/bad2']);
    final exported = await api.exportOpml();
    expect(exported, contains('xmlUrl="$base/a"'));
    expect((await api.importOpml(exported)).existing, 5);
  });

  test(
    'claim is durable before fetching and all callers join the attempt',
    () async {
      final p = await api.subscribe(base);
      final gate = Completer<void>();
      handle = (r) async {
        await gate.future;
        send(r, feed());
      };
      now = now.add(const Duration(hours: 1));
      final automatic = api.refreshDue();
      await until(() => requests > 1);
      await checkDelay(p.id, 1, const Duration(minutes: 114));
      final single = api.refreshPodcast(p.id);
      expect((await api.refresh()).running, isTrue);
      await until(() async => (await api.refreshStatus()).total != 0);
      expect(await api.refresh(), (running: true, done: 0, total: 1));
      gate.complete();
      await single;
      await waitForPass(api);
      expect(await automatic, isTrue);
      expect(requests, 2);
      expect(await api.refreshStatus(), (running: false, done: 0, total: 0));
      await checkDelay(p.id, 0, const Duration(hours: 1));
      await api.unsubscribe(p.id);
      await expectLater(api.refreshPodcast(p.id), status(404));
    },
  );

  test(
    'failure backoff, jitter and conditional success after a clock change',
    () async {
      jitter = 0;
      handle = (r) {
        r.response.headers.set('ETag', '"v1"');
        send(r, feed());
      };
      final p = await api.subscribe(base);
      await checkDelay(p.id, 0, const Duration(minutes: 54));
      handle = (r) {
        r.response.statusCode = 503;
        r.response.close();
      };
      for (var i = 1; i <= 6; i++) {
        await api.refreshPodcast(p.id);
        await checkDelay(
          p.id,
          i,
          i >= 5 ? const Duration(hours: 24) : Duration(minutes: 54 << i),
        );
      }
      expect((await row(p.id))['last_error'], contains('503'));
      expect(await api.refreshDue(), isFalse);
      now = now.subtract(const Duration(minutes: 1));
      jitter = 1;
      handle = (r) {
        expect(r.headers.value('if-none-match'), '"v1"');
        r.response.statusCode = 304;
        r.response.close();
      };
      expect(await api.refreshDue(), isTrue);
      await checkDelay(p.id, 0, const Duration(minutes: 66));
      expect((await row(p.id))['last_error'], isNull);
      expect((await api.episodes(p.id))!.value, hasLength(1));
    },
  );

  test(
    'connection failure restores the count and retries after a minute',
    () async {
      final p = await api.subscribe(base);
      handle = (r) {
        r.response.statusCode = 500;
        r.response.close();
      };
      await api.refreshPodcast(p.id);
      final url = await refusedUrl();
      handle = (r) => r.response.redirect(Uri.parse(url));
      await expectLater(api.refreshPodcast(p.id), offline);
      expect((await row(p.id))['last_error'], contains('refused'));
      await checkDelay(p.id, 1, const Duration(minutes: 1));
      await api.refresh();
      await expectLater(waitForPass(api), offline);
      expect((await api.refreshStatus()).running, isFalse);
      network = ConnectivityResult.none;
      now = now.add(const Duration(minutes: 1));
      await expectLater(api.refresh(), offline);
      expect(await api.refreshDue(), isFalse);
      network = ConnectivityResult.mobile;
      expect(await api.refreshDue(), isTrue);
      await checkDelay(p.id, 1, const Duration(minutes: 1));
    },
  );

  test('manual progress includes failed feeds and a partial outage still completes', () async {
    for (final name in ['working', 'failed', 'offline']) {
      await api.subscribe('$base/$name');
    }
    final gate = Completer<void>();
    final url = await refusedUrl();
    handle = (r) async {
      switch (r.uri.path) {
        case '/working':
          await gate.future;
          send(r, feed());
        case '/failed':
          r.response.statusCode = 404;
          r.response.close();
        default:
          r.response.redirect(Uri.parse(url));
      }
    };
    await api.refresh();
    await until(() async => (await api.refreshStatus()).done == 2);
    expect(await api.refresh(), (running: true, done: 2, total: 3));
    gate.complete();
    await waitForPass(api);
    expect(await api.refreshStatus(), (running: false, done: 0, total: 0));
    expect(
      (await api.podcasts())!.value.where((p) => p.lastError != null),
      hasLength(2),
    );
  });

  Future<int> claimed() async => (await db.query(
    'local_podcasts',
    columns: ['id'],
    where: 'failures = 1',
  )).length;

  test(
    'seven automatic attempts leave room for a single manual refresh',
    () async {
      final shows = [
        for (var i = 0; i < 9; i++) await api.subscribe('$base/$i'),
      ];
      now = now.add(const Duration(hours: 2));
      final gate = Completer<void>();
      handle = (r) async {
        await gate.future;
        send(r, feed());
      };
      final pass = api.refreshDue();
      Future<void>? single;
      try {
        await until(() async => await claimed() == 7)
            .timeout(const Duration(seconds: 2));
        single = api.refreshPodcast(shows.last.id);
        await until(() async => await claimed() == 8)
            .timeout(const Duration(seconds: 2));
        expect((await row(shows[7].id))['failures'], 0);
        expect((await row(shows.last.id))['failures'], 1);
      } finally {
        gate.complete();
      }
      await single;
      expect(await pass, isTrue);
      expect(requests, 18);
    },
  );

  test('closing during a refresh leaves the feed due', () async {
    final p = await api.subscribe(base);
    final started = Completer<void>();
    handle = (_) => started.complete();
    final refresh = expectLater(
      api.refreshPodcast(p.id),
      throwsA(isA<OfflineException>()),
    );
    await started.future;
    expect((await db.query('local_podcasts')).single['failures'], 1);
    await api.close().timeout(const Duration(seconds: 5));
    final closed = (await db.query('local_podcasts')).single;
    expect(closed['failures'], 0);
    expect(closed['last_error'], isNull);
    expect(closed['next_refresh_at'], now.millisecondsSinceEpoch);
    await refresh;
  });

  test('a late fetch cannot write after library replacement', () async {
    final p = await api.subscribe(base);
    final gate = Completer<void>();
    handle = (r) async {
      await gate.future;
      send(r, feed());
    };
    now = now.add(const Duration(hours: 2));
    final pass = api.refreshDue();
    await until(() => requests == 2);
    await store.clearLibrary('replacement', local: true);
    gate.complete();
    await expectLater(pass, status(409));
    expect(await db.query('local_episodes'), isEmpty);
    expect(await db.query('local_feed_aliases'), isEmpty);
    expect(p.id, isPositive);
  });

  test(
    'closing interrupts native fetches and suppresses queued work',
    () async {
      for (var i = 0; i < 9; i++) {
        await api.subscribe('$base/$i');
      }
      handle = (r) {};
      await api.refresh();
      try {
        await until(() async => requests >= 13 && await claimed() == 7)
            .timeout(const Duration(seconds: 2));
      } finally {
        await api.close();
      }
      await expectLater(
        waitForPass(api).timeout(const Duration(seconds: 3)),
        offline,
      );
      await expectLater(api.subscribe(base), offline);
      expect(requests, lessThanOrEqualTo(16));
      expect(await claimed(), 0);
    },
  );

  test('state acknowledgement and unsupported live waiting', () async {
    final states = [EpisodeState.initial(3)];
    final queue = QueueState(episodeIds: [3], updatedAt: now);
    final ack = await api.pushState(episodes: states, queue: queue);
    expect(ack.episodes, same(states));
    expect(ack.queue, same(queue));
    expect(ack.serverId, 'device');
    expect(ack.unknown, isEmpty);
    expect(await api.fetchState(), isNull);
    expect(await api.episodeState(3), isNull);
    await expectLater(
      api.fetchState(wait: const Duration(seconds: 1)),
      throwsA(isA<StateWaitUnsupported>()),
    );
  });

  test('upgrading version 5 keeps the complete server copy, then a local catalogue survives restart', () async {
    final directory = await Directory.systemTemp.createTemp('catalogue-');
    addTearDown(() => directory.delete(recursive: true));
    final path = '${directory.path}/library.db';
    final legacy = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 5,
        onCreate: (db, _) => LocalStore.createSchema(db),
      ),
    );
    final old = LocalStore(legacy);
    await old.setMeta(MetaKey.podcastsEtag, 'saved');
    await old.setMeta(MetaKey.stateEtag, 'state');
    await old.setMeta(MetaKey.serverId, 'server');
    await old.replacePodcasts([
      Podcast(id: 1, title: 'Show', feedUrl: base, showInNewEpisodes: false),
    ], {});
    await legacy.insert('episodes', {
      'id': 2,
      'podcast_id': 1,
      'sort': 0,
      'title': 'Episode',
      'enclosure_url': '$base/audio',
      'removed_from_feed': 0,
    });
    await old.setEpisodeListInfo(1, const EpisodeListInfo('3', 'tag'));
    await old.setDescription(2, 'Notes', '3', replace: true);
    await old.writeStates(
      [EpisodeState.initial(2)],
      queue: QueueState(episodeIds: [2], updatedAt: now),
      pending: {2, null},
    );
    final before = {
      for (final table in [
        'podcasts',
        'episodes',
        'episode_lists',
        'episode_states',
        'descriptions',
        'queue',
        'meta',
      ])
        table: await legacy.query(table),
    };
    await legacy.close();
    final upgraded = await LocalStore.open(databaseFactoryFfi, path);
    expect(await upgraded.getVersion(), 6);
    for (final entry in before.entries) {
      final expected = switch (entry.key) {
        'episodes' => [
          for (final row in entry.value) {...row, 'guid': ''},
        ],
        'episode_lists' => [],
        'meta' =>
          entry.value.where((r) => r['key'] == MetaKey.serverId).toList(),
        _ => entry.value,
      };
      expect(await upgraded.query(entry.key), expected);
    }
    final fresh = LocalStore(upgraded);
    await fresh.clearLibrary('device', local: true);
    final client = LocalApiClient(fresh);
    final podcast = await client.subscribe(base);
    final etag = (await client.podcasts())!.etag;
    await upgraded.close();
    final disk = LocalStore(await LocalStore.open(databaseFactoryFfi, path));
    addTearDown(disk.db.close);
    await disk.load();
    expect(disk.meta(MetaKey.localMode), '1');
    expect(disk.meta(MetaKey.serverId), 'device');
    final restarted = LocalApiClient(disk);
    expect(await restarted.podcasts(ifNoneMatch: etag), isNull);
    expect((await restarted.subscribe(base)).id, podcast.id);
    expect((await restarted.episodes(podcast.id))!.value.single.title, 'Čaj');
    expect(requests, 1);
  });

  test('10,000 episodes and one new item keep the UI isolate responsive', () async {
    final items = [
      for (var i = 0; i < 10000; i++)
        '<item><guid>ep$i</guid><title>Číslo $i 🌊</title><description>Notes for episode $i</description><enclosure url="/audio/$i"/></item>',
    ];
    var body = feed(items.join());
    var ticks = 0;
    handle = (r) {
      send(r, body);
      ticks = 0;
    };
    Future<T> measure<T>(String name, Future<T> Function() action) async {
      final watch = Stopwatch()..start();
      var last = Duration.zero;
      var longest = Duration.zero;
      void tick() {
        final time = watch.elapsed;
        if (time - last > longest) longest = time - last;
        last = time;
        ticks++;
      }

      final timer = Timer.periodic(
        const Duration(milliseconds: 5),
        (_) => tick(),
      );
      try {
        return await action();
      } finally {
        timer.cancel();
        tick();
        expect(ticks, greaterThan(2));
        // ignore: avoid_print
        print(
          '$name took ${watch.elapsedMicroseconds / 1000} ms, longest gap ${longest.inMicroseconds / 1000} ms',
        );
      }
    }

    final p = await measure('subscribe', () => api.subscribe(base));
    expect(p.episodeCount, 10000);
    final last = await db.query(
      'local_episodes',
      columns: ['search_title'],
      orderBy: 'id DESC',
      limit: 1,
    );
    expect(last.single['search_title'], 'cislo 9999 🌊');
    body = feed(
      '<item><title>Extra</title><enclosure url="/new"/></item>${items.take(9999).join()}',
    );
    await measure('refresh', () => api.refreshPodcast(p.id));
    expect((await api.podcasts())!.value.single.episodeCount, 10001);
  });
}

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/core/sync.dart';
import 'package:easypodcast/data/default_sync_service.dart';
import 'package:easypodcast/data/http_api_client.dart';
import 'package:easypodcast/data/local_api_client.dart';
import 'package:easypodcast/data/local_store.dart';
import 'package:easypodcast/data/sqflite_library.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'support.dart' show username, password, serverUrl;

const _server = String.fromEnvironment(
  'PARITY_SERVER',
  defaultValue: serverUrl,
);

class _Device {
  _Device(this.store, this.library, this.sync, this.name);

  final LocalStore store;
  final SqfliteLibrary library;
  final DefaultSyncService sync;
  final String name;

  static Future<_Device> open(
    String name,
    DateTime Function() clock, {
    bool local = false,
  }) async {
    final store = LocalStore(
      await LocalStore.open(
        databaseFactoryFfi,
        'file:transitions-$name?mode=memory',
      ),
    );
    final api = HttpApiClient();
    final library = await SqfliteLibrary.open(store, api, clock: clock);
    final sync = DefaultSyncService(
      api: api,
      store: store,
      library: library,
      observeLifecycle: false,
      clock: clock,
      localClient: () => LocalApiClient(
        store,
        clock: clock,
        network: () async => [ConnectivityResult.none],
      ),
    );
    api.onUnauthorized = sync.handleUnauthorized;
    final device = _Device(store, library, sync, name);
    addTearDown(() async {
      await sync.stop();
      if (!sync.isLocal && sync.isLoggedIn) await sync.logout();
      sync.dispose();
      library.dispose();
      await store.db.close();
    });
    if (local) {
      await sync.useWithoutServer();
    } else {
      await device.connect();
    }
    await sync.start();
    await device.idle();
    return device;
  }

  Future<void> idle() async {
    // ignore: invalid_use_of_visible_for_testing_member
    await sync.whenIdle();
    expect(
      sync.status.value.phase,
      SyncPhase.idle,
      reason: sync.status.value.error,
    );
  }

  Future<void> connect() async {
    await sync.login(
      serverUrl: _server,
      username: username,
      password: password,
      deviceName: name,
    );
    await idle();
  }

  Podcast show(String url) =>
      library.podcasts.singleWhere((p) => p.feedUrl == url);

  List<Episode> list(String url) => library.episodesOf(show(url).id);

  Episode episode(String url, int number) =>
      list(url).singleWhere((e) => e.title == 'Díl $number');

  Future<void> refresh(String url) async {
    await sync.api.refreshPodcast(show(url).id);
    await sync.syncNow();
    await idle();
  }

  Future<List<Object>> contents(String url, {bool ids = true}) async {
    final p = show(url);
    return [
      (
        ids ? p.id : null,
        p.title,
        p.author,
        p.description,
        p.subscribed,
        p.showInNewEpisodes,
        p.episodeCount,
        p.playedCount,
      ),
      for (final e in list(url))
        (
          ids ? e.id : null,
          e.title,
          e.publishedAt,
          e.enclosureUrl,
          e.enclosureLength,
          e.durationS,
          e.removedFromFeed,
          (await sync.api.episode(e.id)).description,
          jsonEncode(library.stateOf(e.id).toJson()..remove('episode_id')),
        ),
      [
        for (final e in library.queue.where((e) => e.podcastId == p.id))
          e.title,
      ],
    ];
  }
}

class _Show {
  bool redirect = true;
  List<int> numbers = [4, 3, 2, 1];
  int revision = 0;

  String get feed =>
      '''<rss version="2.0"><channel>
    <title>Studio</title><description>Řeka 🌊</description>
    ${numbers.map((n) {
        final date = n == 3 ? '' : '<pubDate>${HttpDate.format(DateTime.utc(2025, 1, n))}</pubDate>';
        final guid = n == 2 || n == 3 ? 'ambiguous' : 'guid-$n';
        final path = n == 4 ? 'four-$revision' : '$n';
        return '<item><title>Díl $n</title><guid>$guid</guid>$date'
            '<description>Žlutá řeka $n 🐟</description>'
            '<enclosure url="/audio/$path" length="1234" type="audio/mpeg"/></item>';
      }).join()}
    </channel></rss>''';
}

void main() {
  late _Show show;
  late String url;
  late String alias;
  late DateTime clock;
  DateTime now() => clock;

  setUpAll(() async {
    sqfliteFfiInit();
    final api = HttpApiClient();
    await api.login(
      serverUrl: _server,
      username: username,
      password: password,
      deviceName: 'clock',
    );
    try {
      final state = (await api.fetchState())!.value;
      clock = state.queue?.updatedAt ?? oldestTime;
    } finally {
      await api.logout();
    }
  });

  setUp(() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final prefix =
        'http://127.0.0.1:${server.port}/${DateTime.now().microsecondsSinceEpoch}';
    url = '$prefix/show';
    alias = '$prefix/old';
    show = _Show();
    server.listen((request) async {
      if (show.redirect && request.uri.path.endsWith('/old')) {
        await request.response.redirect(Uri.parse(url), status: 301);
      } else {
        request.response.add(utf8.encode(show.feed));
        await request.response.close();
      }
    });
    clock = stampAfter(clock, nowUtc());
  });

  test('an empty destination takes the archive, ambiguous GUIDs, notes and queue, then a round trip preserves IDs', () async {
    final device = await _Device.open('moving', now, local: true);
    final lib = device.library;
    await lib.subscribe(alias);
    await lib.setShowInNewEpisodes(device.show(url).id, false);
    await lib.enqueue(device.episode(url, 3).id);
    await lib.enqueue(device.episode(url, 4).id);
    await lib.recordPosition(
      device.episode(url, 3).id,
      const Duration(minutes: 4),
      duration: const Duration(minutes: 20),
    );
    await lib.markPlayed(device.episode(url, 1).id);
    show.numbers = [5, 4, 3, 2];
    await device.refresh(url);
    final contents = await device.contents(url, ids: false);
    await device.connect();
    expect(await device.contents(url, ids: false), contents);
    expect(
      device.list(url).singleWhere((e) => e.removedFromFeed).title,
      'Díl 1',
    );
    final original = await device.contents(url);
    final id = device.episode(url, 4).id;
    for (final e in device.list(url)) {
      await lib.description(e.id);
    }
    await device.sync.useWithoutServer();
    await device.idle();
    expect(await device.contents(url), original);
    show.revision++;
    show.numbers = [6, 5, 4, 3, 2];
    await device.refresh(url);
    expect(device.episode(url, 4).id, id);
    expect(device.list(url), hasLength(6));
    await device.connect();
    await device.refresh(url);
    expect(device.episode(url, 4).id, id);
    expect(device.list(url), hasLength(6));
    expect(lib.stateOf(device.episode(url, 3).id).positionMs, 240000);
    expect(lib.stateOf(device.episode(url, 1).id).isPlayed, isTrue);
    expect(lib.queue.map((e) => e.title), ['Díl 3', 'Díl 4']);
    await lib.unsubscribe(device.show(url).id);
  });

  test('the server alias wins, newer states on each side survive, and an existing server copy can move back', () async {
    final server = await _Device.open('staying', now);
    final local = await _Device.open('joining', now, local: true);
    final p = await server.library.subscribe(alias);
    show.redirect = false;
    await local.library.subscribe(alias);
    final first = server.episode(url, 1).id;
    final second = server.episode(url, 2).id;
    await server.library.markPlayed(first);
    await local.library.markPlayed(local.episode(alias, 2).id);
    clock = clock.add(const Duration(seconds: 1));
    await server.library.recordPosition(second, const Duration(minutes: 2));
    await local.library.recordPosition(
      local.episode(alias, 1).id,
      const Duration(minutes: 3),
    );
    await local.library.enqueue(local.episode(alias, 3).id);
    await server.idle();
    await local.connect();
    await server.sync.syncNow();
    expect(local.show(url).id, p.id);
    expect(local.library.stateOf(first).positionMs, 180000);
    expect(local.library.stateOf(second).positionMs, 120000);
    expect(await local.contents(url), await server.contents(url));
    final original = await server.contents(url);
    await server.sync.useWithoutServer();
    await server.idle();
    await server.refresh(url);
    expect(await server.contents(url), original);
    await server.connect();
    expect(await server.contents(url), original);
    await server.library.unsubscribe(p.id);
  });

  test(
    'an unsubscribed show in the queue is visible before the first push',
    () async {
      final device = await _Device.open('unsubscribed', now, local: true);
      final library = device.library;
      final p = await library.subscribe(url);
      await library.enqueue(device.episode(url, 4).id);
      await library.unsubscribe(p.id);
      await device.idle();
      final seen = <List<String>>[];
      library.addListener(() {
        seen.add([for (final e in library.queue) e.title]);
      });
      await device.connect();
      expect(seen, isNotEmpty);
      expect(seen, everyElement(['Díl 4']));
      final id = library.queue.single.podcastId;
      expect(library.podcast(id)!.subscribed, isFalse);
      expect(library.episodesOf(id), hasLength(4));
    },
  );

  for (final seed in [42, 2317, 92017]) {
    test(
      'seed $seed keeps a moving device equal to a connected device',
      () async {
        final random = Random(seed);
        final reference = await _Device.open('reference', now);
        final moving = await _Device.open('traveller', now);
        final p = await reference.library.subscribe(url);
        await moving.sync.syncNow();
        final stable = <String, int>{};
        var next = 5;
        for (var round = 0; round < 4; round++) {
          await moving.sync.useWithoutServer();
          await moving.idle();
          for (var i = 0; i < 5; i++) {
            clock = clock.add(const Duration(milliseconds: 10));
            final number = show.numbers[random.nextInt(show.numbers.length)];
            final id = moving.episode(url, number).id;
            switch (random.nextInt(5)) {
              case 0:
                show.numbers.insert(0, next++);
                if (show.numbers.length > 5) show.numbers.removeLast();
                show.revision++;
                await reference.refresh(url);
                await moving.refresh(url);
              case 1:
                await moving.library.enqueue(id);
              case 2:
                await moving.library.markPlayed(id);
              case 3:
                await moving.library.recordPosition(
                  id,
                  Duration(seconds: 20 + random.nextInt(300)),
                );
              case 4:
                await reference.library.markNew(
                  reference.episode(url, number).id,
                );
            }
          }
          await moving.idle();
          await reference.idle();
          final expected = <String, Map<String, Object?>>{};
          for (final e in moving.list(url)) {
            final here = moving.library.stateOf(e.id);
            final there = reference.library.stateOf(
              reference
                  .list(url)
                  .singleWhere((other) => other.title == e.title)
                  .id,
            );
            expected[e.title] =
                (here.isNewerThan(there) ? here : there).toJson()
                  ..remove('episode_id');
          }
          await moving.connect();
          await reference.sync.syncNow();
          expect(await moving.contents(url), await reference.contents(url));
          final episodes = moving.list(url);
          expect(episodes.length, next - 1);
          for (final e in episodes) {
            expect(stable.putIfAbsent(e.title, () => e.id), e.id);
            expect(
              moving.library.stateOf(e.id).toJson()..remove('episode_id'),
              expected[e.title],
            );
          }
          expect(stable.length, episodes.length);
        }
        await reference.library.unsubscribe(p.id);
      },
    );
  }
}

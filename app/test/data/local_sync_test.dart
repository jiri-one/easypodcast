import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/core/settings.dart';
import 'package:easypodcast/data/default_sync_service.dart';
import 'package:easypodcast/data/local_api_client.dart';
import 'package:easypodcast/data/local_store.dart';
import 'package:easypodcast/data/sqflite_library.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_server.dart';
import 'feed_library_test.dart' show serve, send;
import 'local_api_client_test.dart' show feed, until;

class _Client extends LocalApiClient {
  _Client(super.store, {required super.clock, required super.network})
    : super(jitter: () => 0.5);

  int pulls = 0;
  int listReads = 0;
  int passes = 0;
  int finished = 0;
  int waits = 0;

  @override
  Future<bool> refreshDue() async {
    passes++;
    try {
      return await super.refreshDue();
    } finally {
      finished++;
    }
  }

  @override
  Future<Fetched<List<Podcast>>?> podcasts({
    String? ifNoneMatch,
    Duration? timeout,
  }) {
    pulls++;
    return super.podcasts(ifNoneMatch: ifNoneMatch);
  }

  @override
  Future<Fetched<List<Episode>>?> episodes(
    int podcastId, {
    String? ifNoneMatch,
    Duration? timeout,
  }) {
    listReads++;
    return super.episodes(podcastId, ifNoneMatch: ifNoneMatch);
  }

  @override
  Future<Fetched<StateSnapshot>?> fetchState({
    String? ifNoneMatch,
    Duration? timeout,
    Duration? wait,
    Completer<void>? abort,
  }) {
    if (wait != null) waits++;
    return super.fetchState(ifNoneMatch: ifNoneMatch, wait: wait);
  }
}

void main() {
  setUpAll(sqfliteFfiInit);
  late LocalStore store;
  late Settings settings;
  late TestClock clock;
  late StreamController<bool> network;
  late ConnectivityResult connection;
  late FakeApiClient server;
  late SqfliteLibrary library;
  late DefaultSyncService sync;
  late _Client client;

  Future<void> open({bool local = true, bool withNetwork = true}) async {
    store = LocalStore(
      await LocalStore.open(databaseFactoryFfiNoIsolate, inMemoryDatabasePath),
    );
    SharedPreferences.setMockInitialValues({});
    settings = await Settings.load();
    clock = TestClock();
    network = StreamController<bool>.broadcast(sync: true);
    connection = ConnectivityResult.wifi;
    server = FakeApiClient(FakeServer(clock));
    if (local) {
      await store.clearLibrary('device', local: true);
    } else {
      await store.replacePodcasts([
        const Podcast(
          id: 1,
          title: 'Old',
          feedUrl: 'https://example.invalid/rss',
        ),
      ], {});
      await store.writeStates([EpisodeState.initial(1)], pending: {1});
      await store.setMeta(MetaKey.serverId, 'previous');
    }
    library = await SqfliteLibrary.open(store, server, clock: clock.call);
    sync = DefaultSyncService(
      api: server,
      store: store,
      library: library,
      settings: settings,
      networkUp: withNetwork ? network.stream : null,
      clock: clock.call,
      observeLifecycle: false,
      localClient: () => client = _Client(
        store,
        clock: clock.call,
        network: () async => [connection],
      ),
    );
    await sync.start();
    await sync.whenIdle();
  }

  Future<void> close() async {
    await sync.stop();
    sync.dispose();
    library.dispose();
    settings.dispose();
    await network.close();
    await store.db.close();
  }

  testWidgets(
    'automatic passes follow foreground and playback without live waiting',
    (tester) async {
      await open(withNetwork: false);
      try {
        Future<void> tick() => tester.pump(const Duration(minutes: 15));
        expect(sync.isLocal, isTrue);
        expect(client.passes, 1);
        expect(client.pulls, 1);
        await tick();
        expect(client.passes, 1);
        sync.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await tester.pump();
        expect(client.passes, 2);
        await tick();
        expect(client.passes, 3);
        sync.setPlayingEpisode(1);
        sync.didChangeAppLifecycleState(AppLifecycleState.hidden);
        await tick();
        expect(client.passes, 4);
        sync.setPlayingEpisode(null);
        await tick();
        expect(client.passes, 4);
        sync.setPlayingEpisode(1);
        await tick();
        expect(client.passes, 5);
        sync.setPlayingEpisode(null);
        settings.liveUpdates = false;
        sync.didChangeAppLifecycleState(AppLifecycleState.resumed);
        settings.liveUpdates = true;
        await tester.pump();
        expect(client.passes, 6);
        expect(client.waits, 0);
        expect(client.pulls, 1);
        expect(server.liveStateRequests, isEmpty);
        await sync.stop();
        await tick();
        expect(client.passes, 6);
      } finally {
        await close();
      }
    },
  );

  test('a device session keeps the previous copy and supports offline edits and bulk dismissal', () async {
    await open(local: false);
    addTearDown(close);
    expect(sync.isLoggedIn, isFalse);
    expect(sync.api, same(server));
    expect(library.podcasts, hasLength(1));
    expect(library.hasPending, isTrue);
    connection = ConnectivityResult.none;
    await sync.useWithoutServer();
    await sync.whenIdle();
    expect(sync.api, same(client));
    expect(sync.isLoggedIn, isTrue);
    expect(
      store.meta(MetaKey.serverId),
      matches(
        RegExp(
          r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
        ),
      ),
    );
    expect(library.podcasts.single.title, 'Old');
    expect(library.hasPending, isFalse);
    final url = await serve(
      (r) => send(
        r,
        feed(
          [
            for (var i = 0; i < 6; i++)
              '<item><title>News $i</title><enclosure url="/$i"/><description>Notes $i</description></item>',
          ].join(),
        ),
      ),
    );
    final p = await library.subscribe(url);
    final ids = library.episodesOf(p.id).map((e) => e.id).toList();
    connection = ConnectivityResult.none;
    await library.setShowInNewEpisodes(p.id, false);
    await library.enqueue(ids[2]);
    await library.recordPosition(ids[3], const Duration(seconds: 21));
    await library.markPlayed(ids[4]);
    await library.dismissOlder(ids[1]);
    await sync.freshStateBeforePlay(ids[3]);
    await sync.syncNow();
    expect(library.stateOf(ids[0]).isNew, isTrue);
    expect(library.stateOf(ids[1]).isDismissed, isTrue);
    expect(library.queue.single.id, ids[2]);
    expect(library.inProgress.single.id, ids[3]);
    expect(library.stateOf(ids[4]).isPlayed, isTrue);
    expect(library.stateOf(ids[5]).isDismissed, isTrue);
    expect(library.podcast(p.id)!.playedCount, 1);
    expect(library.podcast(p.id)!.showInNewEpisodes, isFalse);
    expect(await library.description(ids.first), 'Notes 0');
    expect(library.hasPending, isFalse);
    expect(server.pushCalls, 0);
    final saved = await store.load();
    expect(saved.pendingStates, isEmpty);
    expect(saved.queuePending, isFalse);
    expect(saved.queue!.episodeIds, [ids[2]]);
    expect(saved.states, hasLength(4));
  });

  test('one pull at the end of a changed pass while syncNow and a single refresh stay independent', () async {
    await open();
    addTearDown(close);
    final gate = Completer<void>();
    var block = false;
    var waiting = 0;
    final url = await serve((r) async {
      if (block && r.uri.path != '/4') {
        waiting++;
        await gate.future;
      }
      send(
        r,
        feed(
          '<item><title>${block ? 'New' : 'Old'}</title><enclosure url="/a"/></item>',
        ),
      );
    });
    for (var i = 0; i < 5; i++) {
      await library.subscribe('$url/$i');
    }
    block = true;
    final last = library.podcasts.firstWhere((p) => p.feedUrl == '$url/4');
    clock.advance(const Duration(hours: 2));
    connection = ConnectivityResult.none;
    network.add(true);
    await until(() => client.finished == 2);
    expect(waiting, 0);
    connection = ConnectivityResult.mobile;
    network.add(true);
    await until(() => waiting == 3);
    expect(sync.status.value.syncing, isFalse);
    await sync.syncNow().timeout(const Duration(seconds: 2));
    await sync.api.refreshPodcast(last.id).timeout(const Duration(seconds: 2));
    final before = client.pulls;
    gate.complete();
    await until(() => client.finished == 3);
    await sync.whenIdle();
    expect(client.pulls, before + 1);
    for (final p in library.podcasts) {
      expect(library.episodesOf(p.id).single.title, 'New');
    }
    network.add(true);
    await until(() => client.finished == 4);
    await sync.whenIdle();
    expect(client.pulls, before + 1);
  });

  test('the first pull after disconnect reuses the saved list until the feed changes', () async {
    await open(local: false);
    addTearDown(close);
    final url = await serve((r) => send(r, feed()));
    server.server
      ..addPodcast(7, 'Previous')
      ..setFeedUrl(7, url)
      ..addEpisodes(7, 1);
    await sync.login(
      serverUrl: 'https://example.invalid',
      username: 'test',
      password: 'secret',
      deviceName: 'Fixture',
    );
    await sync.whenIdle();
    final saved = library.episodesOf(7).single;
    connection = ConnectivityResult.none;
    await sync.useWithoutServer();
    await sync.whenIdle();
    expect(client.pulls, 1);
    expect(client.listReads, 0);
    expect(library.episodesOf(7).single.id, saved.id);
    final list = (await store.load()).episodeLists[7]!;
    expect(list.version, '0');
    expect(list.etag, isNull);
    connection = ConnectivityResult.wifi;
    await sync.api.refreshPodcast(7);
    await sync.syncNow();
    expect(client.listReads, 1);
    expect(
      library.episodesOf(7).singleWhere((e) => !e.removedFromFeed).title,
      'Čaj',
    );
    expect(library.episode(saved.id)!.removedFromFeed, isTrue);
  });

  test(
    'a server episode list arriving after the choice of local mode stays out',
    () async {
      await open(local: false);
      addTearDown(close);
      server.server.addPodcast(7, 'Previous');
      final episode = server.server.addEpisodes(7, 1).single;
      final gate = Completer<void>();
      server.beforeEpisodes = (_) => gate.future;
      await sync.login(
        serverUrl: 'https://example.invalid',
        username: 'test',
        password: 'secret',
        deviceName: 'Fixture',
      );
      await until(() => server.episodesCalls[7] == 1);
      connection = ConnectivityResult.none;
      sync.handleUnauthorized();
      await sync.useWithoutServer();
      await sync.whenIdle();
      gate.complete();
      await settle();
      expect(library.episode(episode), isNull);
      expect(library.podcasts.single.title, 'Previous');
      expect((await store.load()).episodes, isEmpty);
      expect(store.meta(MetaKey.token), isNull);
      expect(sync.isLocal, isTrue);
    },
  );

  test(
    'choosing local mode again leaves a running refresh and its library alone',
    () async {
      await open();
      addTearDown(close);
      final old = client;
      final gate = Completer<void>();
      var requests = 0;
      final url = await serve((r) async {
        if (++requests == 2) await gate.future;
        send(r, feed());
      });
      await library.subscribe(url);
      clock.advance(const Duration(hours: 2));
      network.add(true);
      await until(() => requests == 2);
      await sync.useWithoutServer();
      await sync.whenIdle();
      gate.complete();
      await until(() => old.finished == 2);
      await sync.whenIdle();
      expect(client, same(old));
      expect(library.podcasts.single.feedUrl, url);
      expect(await store.db.query('local_episodes'), hasLength(1));
    },
  );

  test(
    'an exit request cancels hanging native work and blocks new calls',
    () async {
      await open();
      addTearDown(close);
      final started = Completer<void>();
      final url = await serve((r) => started.complete());
      final subscription = expectLater(
        library.subscribe(url),
        throwsA(isA<OfflineException>()),
      );
      await started.future;
      expect(await sync.didRequestAppExit(), AppExitResponse.exit);
      await subscription.timeout(const Duration(seconds: 3));
      await expectLater(
        library.subscribe(url),
        throwsA(isA<OfflineException>()),
      );
    },
  );
}

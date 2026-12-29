import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/data/default_sync_service.dart';
import 'package:easypodcast/data/local_store.dart';
import 'package:easypodcast/data/sqflite_library.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_server.dart';
import 'local_test_support.dart';

void main() {
  setUpAll(sqfliteFfiInit);
  late LocalStore store;
  late FakeApiClient api;
  late SqfliteLibrary library;
  late DefaultSyncService sync;
  late String address;
  final date = DateTime.utc(2026, 11, 1);

  setUp(() async {
    address = await serve(
      (r) => send(
        r,
        feed('''
      <item><title>A</title><guid>fixed</guid><enclosure url="/moved"/></item>
      <item><title>B</title><pubDate>Sun, 01 Nov 2026 00:00:00 GMT</pubDate><guid>new</guid><enclosure url="/2"/></item>
      <item><title>C</title><guid>same</guid><enclosure url="/3"/></item>
      <item><title>D</title><guid>same</guid><enclosure url="/4"/></item>'''),
      ),
    );
    store = await openTestStore(local: false);
    final server = FakeServer(TestClock(nowUtc()));
    api = FakeApiClient(server)..token = 'session';
    await store.setMeta(MetaKey.token, api.token);
    await store.setMeta(MetaKey.serverId, server.serverId);
    await store.replacePodcasts([
      Podcast(
        id: 1,
        title: 'Studio',
        feedUrl: address,
        lastError: 'failure',
        showInNewEpisodes: false,
      ),
      Podcast(
        id: 2,
        title: 'Past',
        feedUrl: '$address/past',
        subscribed: false,
      ),
    ], {});
    await store.replaceEpisodes(1, [
      for (final id in [1, 2, 3, 4, 5])
        Episode(
          id: id,
          podcastId: 1,
          title: 'Díl $id',
          guid: id == 1 ? 'fixed' : '',
          publishedAt: id == 2 ? date : null,
          enclosureUrl: '$address/$id',
          removedFromFeed: id == 5,
        ),
    ], const EpisodeListInfo('old', 'tag'));
    await store.setDescription(5, 'Příliš žluťoučký 🦊', 'old', replace: true);
    await store.writeStates(
      [EpisodeState.initial(5), EpisodeState.initial(99)],
      pending: {5, 99, null},
      queue: QueueState(episodeIds: [1, 99, 5], updatedAt: date),
    );
    library = await SqfliteLibrary.open(store, api);
    sync = DefaultSyncService(
      api: api,
      store: store,
      library: library,
      disconnectTimeout: const Duration(milliseconds: 200),
      observeLifecycle: false,
    );
    addTearDown(() async {
      await sync.stop();
      sync.dispose();
      library.dispose();
      await store.db.close();
    });
  });

  for (final scenario in ['offline', 'signed out', 'gone']) {
    test(
      'keeps the copy, playback and matching identities when $scenario',
      () async {
        api.online = scenario == 'gone';
        if (scenario == 'signed out') await sync.logout();
        if (scenario == 'gone') api.statusOverride = 502;
        sync.setPlayingEpisode(1);
        await library.recordPosition(1, const Duration(minutes: 5));
        await sync.useWithoutServer();
        expect(library.playingEpisodeId, 1);
        expect(library.stateOf(1).positionMs, 300000);
        expect(library.pendingCount, 3);
        final saved = await store.load();
        expect(saved.queue!.episodeIds, [1, 5]);
        expect(saved.queuePending, isTrue);
        expect(saved.pendingStates, {1, 5});
        expect(saved.states.map((s) => s.episodeId), [1, 5]);
        expect(saved.episodes.first.guid, isEmpty);
        expect(store.meta(MetaKey.token), isNull);
        expect(library.queueHeadId, 1);
        expect(await store.db.query('local_podcasts'), hasLength(2));
        final p = (await sync.api.podcasts())!.value.single;
        expect(p.showInNewEpisodes, isFalse);
        expect(p.lastError, isNull);
        Future<List<int>> ids() async =>
            (await sync.api.episodes(1))!.value.map((e) => e.id).toList();
        expect(await ids(), [1, 2, 3, 4, 5]);
        expect(await sync.api.searchPodcast(1, 'zlutoucky'), [5]);
        expect((await sync.api.episode(2)).description, isEmpty);
        await sync.api.refreshPodcast(1);
        expect(await ids(), [1, 2, 3, 4, 5]);
        expect(
          (await sync.api.episode(1)).episode.enclosureUrl,
          '$address/moved',
        );
        expect((await sync.api.episode(5)).description, 'Příliš žluťoučký 🦊');
        expect(await store.db.query('local_ambiguous_guids'), hasLength(1));
        await library.recordPosition(1, const Duration(minutes: 6));
        expect((await store.load()).states.first.positionMs, 360000);
      },
    );
  }

  for (final taken in [false, true]) {
    test(
      'without a GUID ${taken ? 'an address goes before' : 'a new address is found by'} title and date',
      () async {
        await store.db.update('episodes', {
          'title': 'B',
          'enclosure_url': '$address/2?old',
        }, where: 'id = 2');
        if (taken) {
          await store.db.update('episodes', {
            'enclosure_url': '$address/2',
          }, where: 'id = 4');
        }
        api.online = false;
        await sync.useWithoutServer();
        for (var i = 0; i < 2; i++) {
          await sync.api.refreshPodcast(1);
          final list = (await sync.api.episodes(1))!.value;
          final found = list.singleWhere((e) => e.enclosureUrl == '$address/2');
          expect(found.id, taken ? 4 : 2);
          expect(found.title, 'B');
          expect(list, hasLength(taken ? 6 : 5));
        }
      },
    );
  }

  test('archived episodes in the middle keep their place and do not count in feed order', () async {
    await store.db.update('episodes', {
      'removed_from_feed': 1,
    }, where: 'id = 3');
    api.online = false;
    await sync.useWithoutServer();
    expect((await sync.api.episodes(1))!.value.map((e) => e.id), [
      1,
      2,
      3,
      4,
      5,
    ]);
    final text = utf8.decode(gzip.decode(await sync.saveBackup()));
    final doc = jsonDecode(const LineSplitter().convert(text)[1])['podcast'];
    final items = doc['episodes'] as List;
    expect(items.map((e) => e['id']), [1, 2, 4, 3, 5]);
    expect(items.map((e) => e['feed_order']), [0, 1, 2, null, null]);
  });

  for (final action in ['enqueue', 'dismiss older']) {
    test('a pending $action survives disconnect', () async {
      api.server.addPodcast(1, 'Studio');
      api.server.listEpisodes(1)!.addAll(library.episodesOf(1));
      final waiting = Completer<void>();
      final reply = Completer<void>();
      api.beforeStateReply = () {
        waiting.complete();
        return reply.future;
      };
      final command = action == 'enqueue'
          ? library.enqueue(3)
          : library.dismissOlder(2);
      await waiting.future;
      api.online = false;
      await sync.useWithoutServer();
      reply.complete();
      await command;

      final saved = await store.load();
      if (action == 'enqueue') {
        expect(saved.queue!.episodeIds, [1, 5, 3]);
        expect(saved.queuePending, isTrue);
      } else {
        expect(library.stateOf(2).status, EpisodeStatus.dismissed);
        expect(library.stateOf(4).isDismissed, isTrue);
        expect(saved.pendingStates, contains(2));
        expect(library.stateOf(5).isNew, isTrue);
      }
    });
  }

  test(
    'a change of an unknown episode during the disconnect is dropped',
    () async {
      var copied = false;
      final done = library.disconnect('device', () => copied = true);
      while (!copied) {
        await library.markNew(99);
      }
      await done;
      expect((await store.load()).states.map((s) => s.episodeId), [5]);
    },
  );

  test(
    'disconnect keeps dates, order and search across copy batches',
    () async {
      final episodes = [
        for (var i = 0; i < 270; i++)
          Episode(
            id: 1000 + i,
            podcastId: 1,
            title: 'Díl $i',
            publishedAt: i == 128 ? null : date.subtract(Duration(days: i)),
            enclosureUrl: '$address/$i',
          ),
      ];
      await store.replaceEpisodes(
        1,
        episodes,
        const EpisodeListInfo('v2', 'tag'),
      );
      await store.db.execute('UPDATE episodes SET sort = 2 * sort + 1');
      for (var i = 120; i < 136; i++) {
        await store.setDescription(
          1000 + i,
          'Řeka $i ${'x' * 10000}',
          'v2',
          replace: true,
        );
      }

      api.online = false;
      await sync.useWithoutServer();
      final copied = (await sync.api.episodes(1))!.value;
      expect(copied.map((e) => e.id), episodes.map((e) => e.id));
      expect(
        copied.map((e) => e.publishedAt),
        episodes.map((e) => e.publishedAt),
      );
      expect(await sync.api.searchPodcast(1, 'reka 128'), [1128]);
      expect(await sync.api.searchPodcast(1, 'dil 269'), [1269]);
    },
  );

  test('a replacement server cannot overwrite the copy being kept', () async {
    api.server.serverId = 'different';
    api.server.addPodcast(1, 'Different');
    await sync.useWithoutServer();
    expect(library.podcast(1)!.title, 'Studio');
    expect((await store.load()).episodes, hasLength(5));
    expect(api.syncCalls, isNot(contains('podcasts')));
  });

  test('sends and pulls before revoking the active token', () async {
    api.server.addPodcast(1, 'Studio');
    final id = api.server.addEpisodes(1, 1).single;
    await library.recordPosition(id, const Duration(minutes: 2));
    await sync.useWithoutServer();
    expect(api.syncCalls, ['push', 'state', 'podcasts', 'logout']);
    expect(api.server.states[id]!.positionMs, 120000);
    expect(library.episode(id), isNotNull);
    expect(api.token, isNull);
  });

  test(
    'a stalled pull and a late detail stay outside the new library',
    () async {
      api.server.addPodcast(1, 'Late');
      final gate = Completer<void>();
      api.beforePodcasts = () => gate.future;
      api.beforeEpisode = (_) => gate.future;
      final id = api.server.addEpisodes(1, 1).single;
      final detail = library.description(id);
      await sync.useWithoutServer().timeout(const Duration(seconds: 2));
      gate.complete();
      await detail;
      await settle();
      expect(library.podcast(1)!.title, 'Studio');
      expect(await store.description(id), isNull);
      expect((await store.load()).episodes, hasLength(5));
    },
  );

  test(
    'catalogue write failure rolls back the copy, session and token',
    () async {
      api.online = false;
      await store.db.execute(
        "CREATE TRIGGER broken BEFORE INSERT ON local_episodes BEGIN SELECT RAISE(ABORT, 'full'); END",
      );
      await expectLater(
        sync.useWithoutServer(),
        throwsA(isA<DatabaseException>()),
      );
      expect(sync.isLocal, isFalse);
      expect(store.meta(MetaKey.token), 'session');
      expect((await store.load()).queue!.episodeIds, [1, 99, 5]);
      expect(await store.db.query('local_podcasts'), isEmpty);
      expect((await store.description(5))!.text, 'Příliš žluťoučký 🦊');
      await store.db.execute('DROP TRIGGER broken');
      await sync.useWithoutServer();
      expect(sync.isLocal, isTrue);
    },
  );
}

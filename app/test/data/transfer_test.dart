import 'dart:async';
import 'dart:convert';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/core/sync.dart';
import 'package:easypodcast/data/default_sync_service.dart';
import 'package:easypodcast/data/http_api_client.dart';
import 'package:easypodcast/data/local_store.dart';
import 'package:easypodcast/data/sqflite_library.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'local_test_support.dart';
import 'silent_player.dart';

typedef Json = Map<String, dynamic>;

class _Server {
  final calls = <String>[];
  final imports = <Json>[];
  final sent = <Json>[];
  final podcasts = <String, Json>{};
  final episodes = <String, Json>{};
  FutureOr<void> Function(String)? onRequest;
  String? fail;
  int status = 500;
  int firstId = 10;
  bool collapse = false;

  Future<http.Response> reply(http.Request request) async {
    final path = request.url.pathSegments.last;
    calls.add(path);
    await onRequest?.call(path);
    if (path == fail) return http.Response('{}', status);
    http.Response json(Object data) =>
        http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
    if (path == 'login') {
      return json({'device_id': 1, 'server_id': 'server', 'token': 'new'});
    }
    expect(request.headers['authorization'], 'Bearer new');
    switch (path) {
      case 'logout':
        return http.Response('', 204);
      case 'import':
        expect(request.bodyBytes.length, lessThan(900 * 1024));
        final doc = jsonDecode(utf8.decode(request.bodyBytes)) as Json;
        imports.add(doc);
        final url = doc['feed_url'] as String;
        final p = podcasts.putIfAbsent(
          url,
          () => {
            'id': podcasts.length + 1,
            'feed_url': url,
            'title': doc['title'],
            'subscribed': doc['subscribed'],
            'episodes_version': '1',
          },
        );
        final ids = <int>[];
        for (final e in (doc['episodes'] as List).cast<Json>()) {
          expect(e.containsKey('id'), isFalse);
          final key = collapse ? url : e['enclosure_url'] as String;
          final episode = episodes.putIfAbsent(
            key,
            () => {
              ...e,
              'id': episodes.length + firstId,
              'podcast_id': p['id'],
            },
          );
          ids.add(episode['id'] as int);
        }
        return json({'episode_ids': ids});
      case 'podcasts':
        return json(podcasts.values.where((p) => p['subscribed']).toList());
      case 'episodes':
        final id = int.parse(request.url.pathSegments[2]);
        return json(
          episodes.values.where((e) => e['podcast_id'] == id).toList(),
        );
      case 'state':
        if (request.method == 'POST') {
          final body = jsonDecode(request.body) as Json;
          sent.add(body);
          return json({...body, 'unknown': [], 'future': []});
        }
        return json({
          'server_id': 'server',
          'server_time': formatTime(nowUtc()),
          'episodes': [],
        });
      default:
        return json(episodes.values.singleWhere((e) => '${e['id']}' == path));
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  late LocalStore store;
  late SqfliteLibrary library;
  late DefaultSyncService sync;
  late _Server server;
  late String url;
  late int first;
  late int second;
  late int stops;
  late String items;

  setUp(() async {
    stops = 0;
    store = await openTestStore();
    server = _Server();
    final api = HttpApiClient(client: MockClient(server.reply));
    library = await SqfliteLibrary.open(store, api);
    sync =
        DefaultSyncService(
            api: api,
            store: store,
            library: library,
            observeLifecycle: false,
          )
          ..stopPlayer = () async {
            stops++;
          };
    api.onUnauthorized = sync.handleUnauthorized;
    items = '<item><title>A</title><enclosure url="/a"/></item><item><title>B</title><enclosure url="/b"/></item>';
    url = await serve((r) => send(r, feed(items)));
    final p = await library.subscribe(url);
    first = library.episodesOf(p.id).first.id;
    second = library.episodesOf(p.id).last.id;
    await library.enqueue(second);
    await library.enqueue(first);
    await library.recordPosition(first, const Duration(seconds: 15));
    addTearDown(() async {
      await sync.stop();
      sync.dispose();
      library.dispose();
      await store.db.close();
    });
  });
  Future<void> connect([LibraryTransfer? transfer]) => sync.login(
    serverUrl: 'https://studio.invalid/api',
    username: 'test',
    password: 'fixture',
    deviceName: 'Test',
    transfer: transfer,
  );
  for (final stage in ['login', 'import', 'podcasts', 'episodes']) {
    for (final cancel in [false, true]) {
      test(
        '${cancel ? 'cancel' : 'error'} during $stage leaves the database unchanged and allows retry',
        () async {
          final before = await dump(store.db);
          final local = sync.api;
          final transfer = LibraryTransfer();
          if (cancel) {
            server.onRequest = (s) {
              if (s == stage) transfer.cancel();
            };
          } else {
            server.fail = stage;
          }
          await expectLater(
            connect(transfer),
            throwsA(
              cancel
                  ? isA<TransferCancelled>()
                  : stage == 'login'
                  ? isA<ApiException>()
                  : isA<TransferFailed>(),
            ),
          );
          expect(stops, 0);
          expect(sync.api, same(local));
          expect(await dump(store.db), before);
          if (cancel || stage != 'login') expect(server.calls.last, 'logout');
          server
            ..onRequest = null
            ..fail = null;
          await connect();
          expect(sync.isLocal, isFalse);
          expect(server.episodes, hasLength(2));
          expect(library.queue.map((e) => e.id), [11, 10]);
        },
      );
    }
  }

  for (final cancel in [false, true]) {
    test(
      '${cancel ? 'cancel' : 'error'} during recheck keeps the manual refresh and permits retry',
      () async {
        final transfer = LibraryTransfer();
        late Map<String, Object?> refreshed;
        server.onRequest = (stage) async {
          if (stage != 'import') return;
          if (server.imports.isEmpty) {
            items = '<item><title>C</title><enclosure url="/c"/></item>';
            await sync.api.refreshPodcast(library.podcasts.single.id);
            refreshed = await dump(store.db);
          } else if (cancel) {
            transfer.cancel();
          } else {
            server.fail = 'import';
          }
        };
        await expectLater(
          connect(transfer),
          throwsA(cancel ? isA<TransferCancelled>() : isA<TransferFailed>()),
        );
        expect(stops, 0);
        expect(server.calls.last, 'logout');
        expect(await dump(store.db), refreshed);
        server
          ..onRequest = null
          ..fail = null;
        await connect();
        expect(library.episodesOf(library.podcasts.single.id), hasLength(3));
      },
    );
  }

  for (final status in [400, 401, 404, 422]) {
    test(
      'import $status keeps the local session and reports the cause',
      () async {
        server
          ..fail = 'import'
          ..status = status;
        final before = await dump(store.db);
        await expectLater(
          connect(),
          throwsA(
            isA<TransferFailed>()
                .having(
                  (e) => e.title,
                  'title',
                  [400, 422].contains(status) ? 'Studio' : null,
                )
                .having((e) => e.unsupported, 'unsupported', status == 404),
          ),
        );
        expect(sync.isLocal, isTrue);
        expect(await dump(store.db), before);
        expect(server.calls.last, 'logout');
      },
    );
  }

  test('newest position wins after a collision, listeners see a complete copy and only translated IDs are sent', () async {
    server.collapse = true;
    await library.recordPosition(second, const Duration(minutes: 2));
    final seen = <(bool, int, int)>[];
    library.addListener(() {
      seen.add((sync.isLocal, library.podcasts.length, library.queue.length));
    });
    sync.stopPlayer = () async {
      expect(server.calls.last, 'episodes');
      await library.recordPositionAt(
        first,
        const Duration(minutes: 4),
        updatedAt: nowUtc().add(const Duration(minutes: 1)),
      );
    };
    await connect();
    expect(seen, [(true, 1, 2), (false, 1, 1)]);
    final saved = await store.load();
    expect(saved.states.single.episodeId, 10);
    expect(saved.states.single.positionMs, 240000);
    expect(saved.pendingStates, {10});
    expect(saved.queuePending, isTrue);
    expect(saved.queue!.episodeIds, [10]);
    expect(await store.db.query('local_episodes'), isEmpty);
    expect(sync.serverUrl, 'https://studio.invalid');
    expect(sync.deviceName, 'Test');
    expect(store.meta(MetaKey.lastSync), isNull);
    await library.markPlayed(first);
    await library.enqueue(second);
    await library.recordPosition(first, const Duration(minutes: 9));
    await sync.start();
    await sync.whenIdle();
    expect(server.sent.single['queue']['episode_ids'], [10]);
    expect((server.sent.single['episodes'] as List).single['episode_id'], 10);
    expect((await store.load()).states.single.episodeId, 10);
  });

  test('a new podcast, a refresh and listening while importing are rechecked before the server list', () async {
    server.onRequest = (stage) async {
      if (stage == 'import' && server.imports.isEmpty) {
        items = '<item><title>C</title><enclosure url="/c"/></item>';
        final p = await library.subscribe('$url/added');
        await library.recordPosition(
          library.episodesOf(p.id).single.id,
          const Duration(seconds: 21),
        );
        await sync.api.refreshPodcast(
          library.podcasts.firstWhere((e) => e.feedUrl == url).id,
        );
      }
      if (stage == 'podcasts') expect(server.imports, hasLength(3));
    };
    await connect();
    expect(library.podcasts, hasLength(2));
    expect(library.inProgress, hasLength(2));
    final changed = server.imports.firstWhere(
      (e) => (e['episodes'] as List).length == 3,
    );
    final list = changed['episodes'] as List;
    expect(list.map((e) => e['title']), ['C', 'A', 'B']);
    expect(list.map((e) => e['feed_order']), [0, null, null]);
  });

  test(
    'an alias added without changing the episode list is imported too',
    () async {
      server.onRequest = (stage) async {
        if (stage == 'import' && server.imports.isEmpty) {
          await store.db.insert('local_feed_aliases', {
            'url': '$url/other',
            'podcast_id': library.podcasts.single.id,
          });
        }
      };
      await connect();
      expect(server.imports, hasLength(2));
      expect(server.imports.last['aliases'], ['$url/other']);
    },
  );

  test('changes after the server list are retried at commit', () async {
    var lists = 0;
    server.onRequest = (stage) async {
      if (stage != 'episodes') return;
      switch (lists++) {
        case 0:
          await library.subscribe('$url/new');
        case 1:
          final p = library.podcasts.firstWhere((p) => p.feedUrl == url);
          await library.setShowInNewEpisodes(p.id, false);
      }
    };
    await connect();
    expect(library.podcasts, hasLength(2));
    expect(server.imports, hasLength(3));
    expect(server.imports.last['show_in_new_episodes'], isFalse);
    expect(server.calls.where((s) => s == 'podcasts'), hasLength(3));
    expect(stops, 4);
  });

  test(
    'playback restarted during a move cannot continue as another episode',
    () async {
      server.firstId = first - 1;
      final engine = SilentEngine();
      final player = await openSilentPlayer(engine, library, sync);
      await player.play(first);
      engine.position = const Duration(minutes: 5);
      final stopped = restartAfterStop(player, sync);
      await connect();
      expect(stopped, [first, first]);
      expect(library.episode(first)!.title, 'B');
      expect(library.stateOf(first).positionMs, 0);
      expect(player.current, isNull);
      await player.resume();
      expect(player.current!.title, 'A');
      expect(engine.position, const Duration(minutes: 5));
    },
  );

  test(
    'another pass of a move saves what was played since the last one',
    () async {
      final engine = SilentEngine();
      final player = await openSilentPlayer(engine, library, sync);
      sync.stopPlayer = player.stop;
      server.onRequest = (stage) async {
        if (server.podcasts.length != 1) return;
        if (stage == 'episodes') await library.subscribe('$url/new');
        if (stage == 'import') {
          await player.play(first);
          engine.position = const Duration(minutes: 20);
        }
      };
      await connect();
      expect(library.podcasts, hasLength(2));
      final e = library.inProgress.single;
      expect(e.title, 'A');
      expect(library.stateOf(e.id).positionMs, 1200000);
    },
  );

  test(
    'an unsubscribed show in the queue moves although the server hides it',
    () async {
      await library.unsubscribe(library.podcasts.single.id);
      await connect();
      expect(library.podcasts, isEmpty);
      expect(library.queue.map((e) => e.title), ['B', 'A']);
      final id = library.queue.first.podcastId;
      expect(library.podcast(id)!.subscribed, isFalse);
    },
  );

  test('an episode saved between two parts of a podcast follows in the next pass', () async {
    final text = 'x' * 8000;
    items = [
      for (var i = 0; i < 130; i++)
        '<item><title>$i</title><description>$text</description><enclosure url="/many/$i"/></item>',
    ].join();
    final id = library.podcasts.single.id;
    await sync.api.refreshPodcast(id);
    server.onRequest = (stage) async {
      if (stage != 'import' || server.imports.isNotEmpty) return;
      items =
          '<item><title>Latest</title><enclosure url="/latest"/></item>$items';
      await sync.api.refreshPodcast(id);
    };
    await connect();
    final list = library.episodesOf(library.podcasts.single.id);
    expect(list, hasLength(133));
    expect(list.map((e) => e.title), contains('Latest'));
  });

  test('an unmapped position cannot commit or loop forever', () async {
    await library.markNew(first + 9000);
    final before = await dump(store.db);
    await expectLater(connect(), throwsA(isA<TransferFailed>()));
    expect(server.calls.where((s) => s == 'podcasts'), hasLength(3));
    expect(await dump(store.db), before);
    expect(sync.isLocal, isTrue);
  });

  for (final cancel in [false, true]) {
    test(
      'a move reads four lists at once and drains them on ${cancel ? 'cancel' : 'success'}',
      () async {
        for (var i = 0; i < 5; i++) {
          items =
              '<item><title>A</title><enclosure url="/a$i"/></item><item><title>B</title><enclosure url="/b$i"/></item>';
          await library.subscribe('$url/$i');
        }
        final transfer = LibraryTransfer();
        var running = 0;
        var peak = 0;
        server.onRequest = (stage) async {
          if (stage != 'episodes') return;
          running++;
          if (running > peak) peak = running;
          await Future<void>.delayed(Duration.zero);
          if (cancel) transfer.cancel();
          running--;
        };
        if (cancel) {
          await expectLater(
            connect(transfer),
            throwsA(isA<TransferCancelled>()),
          );
          expect(sync.isLocal, isTrue);
          expect(server.calls.last, 'logout');
        } else {
          await connect(transfer);
          expect(library.podcasts, hasLength(6));
          for (final p in library.podcasts) {
            expect(library.episodesOf(p.id), hasLength(2));
          }
        }
        expect(peak, 4);
        expect(running, 0);
        expect(
          server.calls.where((s) => s == 'episodes'),
          hasLength(cancel ? 4 : 6),
        );
      },
    );
  }

  test('due feeds wait for the end of a move, even a failed one', () async {
    await sync.start();
    await sync.whenIdle();
    items = '<item><title>Latest</title><enclosure url="/a"/></item>';
    await store.db.update('local_podcasts', {'next_refresh_at': 0});
    final refreshed = Completer<void>();
    library.addListener(() {
      if (!refreshed.isCompleted && library.episode(first)?.title == 'Latest') {
        refreshed.complete();
      }
    });
    var early = true;
    server
      ..fail = 'import'
      ..onRequest = (stage) async {
        if (stage != 'import') return;
        sync.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        early = refreshed.isCompleted;
      };
    await expectLater(connect(), throwsA(isA<TransferFailed>()));
    expect(early, isFalse);
    await refreshed.future.timeout(const Duration(seconds: 3));
    expect(sync.isLocal, isTrue);
  });

  test('a failed transaction rolls everything back', () async {
    await store.db.execute(
      "CREATE TRIGGER broken BEFORE INSERT ON episodes BEGIN SELECT RAISE(ABORT, 'full'); END",
    );
    final before = await dump(store.db);
    await expectLater(connect(), throwsA(isA<TransferFailed>()));
    expect(await dump(store.db), before);
    expect(sync.isLocal, isTrue);
    expect(server.calls.last, 'logout');
    await store.db.execute('DROP TRIGGER broken');
    await connect();
    expect(server.episodes, hasLength(2));
  });

  test('switch off replaces without sending any local changes', () async {
    await connect(LibraryTransfer(move: false));
    expect(server.imports, isEmpty);
    expect(sync.isLocal, isFalse);
    expect(library.podcasts, isEmpty);
    expect(library.queue, isEmpty);
    expect((await store.load()).states, isEmpty);
    expect(stops, 2);
  });
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/core/sync.dart';
import 'package:easypodcast/data/default_sync_service.dart';
import 'package:easypodcast/data/http_api_client.dart';
import 'package:easypodcast/data/local_store.dart';
import 'package:easypodcast/data/sqflite_library.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'local_test_support.dart';
import 'silent_player.dart';

List<Map<String, dynamic>> decode(Uint8List bytes) => const LineSplitter()
    .convert(utf8.decode(gzip.decode(bytes)))
    .map((line) => jsonDecode(line) as Map<String, dynamic>)
    .toList();

Uint8List encode(List<Object?> lines) => Uint8List.fromList(
  gzip.encode(utf8.encode('${lines.map(jsonEncode).join('\n')}\n')),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  late LocalStore store;
  late SqfliteLibrary library;
  late DefaultSyncService sync;
  late String url;
  late String items;
  late int podcast;
  late int stops;
  late int confirmations;
  late Uint8List file;
  late Map<String, Object?> original;
  Completer<void>? gate;
  Completer<void>? started;
  final now = DateTime.utc(2026, 12, 1);
  Future<bool> confirm(DateTime time, int count) async {
    confirmations++;
    expect(time, now);
    expect(count, 2);
    return true;
  }

  setUp(() async {
    gate = started = null;
    stops = confirmations = 0;
    store = await openTestStore();
    final server = HttpApiClient();
    library = await SqfliteLibrary.open(store, server);
    sync =
        DefaultSyncService(
            api: server,
            store: store,
            library: library,
            clock: () => now,
            observeLifecycle: false,
          )
          ..stopPlayer = () async {
            stops++;
          };
    items = '<item><title>Čaj 🫖</title><guid>repeat</guid><description>Žlutá řeka 🌊</description><enclosure url="/a"/></item><item><title>B</title><guid>repeat</guid><enclosure url="/b"/></item>';
    url = await serve((r) async {
      if (r.uri.path == '/redirect') {
        await r.response.redirect(Uri.parse('$url/studio'), status: 301);
        return;
      }
      if (gate != null) {
        started!.complete();
        await gate!.future;
      }
      send(r, feed(items));
    });
    final p = await library.subscribe('$url/redirect');
    podcast = p.id;
    final list = library.episodesOf(podcast);
    await library.setShowInNewEpisodes(p.id, false);
    await library.enqueue(list.last.id);
    await library.enqueue(list.first.id);
    await library.recordPosition(
      list.first.id,
      const Duration(minutes: 10),
      duration: const Duration(hours: 1),
    );
    await library.markPlayed(list.last.id);
    items = '<item><title>Current</title><guid>today</guid><enclosure url="/c"/></item>';
    await sync.api.refreshPodcast(p.id);
    await library.subscribe('$url/extra');
    file = await sync.saveBackup();
    original = await dump(store.db);
    addTearDown(() async {
      if (gate != null && !gate!.isCompleted) gate!.complete();
      await sync.stop();
      sync.dispose();
      library.dispose();
      await store.db.close();
    });
  });
  test('a restore holds the library while awaiting confirmation', () async {
    final restored = await sync.restoreBackup(file, (_, _) async {
      await expectLater(
        sync.restoreBackup(file, (_, _) async => false),
        throwsStateError,
      );
      return false;
    });
    expect(restored, isFalse);
    expect(await dump(store.db), original);
    expect(await sync.restoreBackup(file, confirm), isTrue);
  });

  test('restoring twice preserves the documents, queue and search with fresh IDs each time', () async {
    final rows = decode(file);
    expect(rows, hasLength(5));
    expect(rows.first, {
      'format': 'easypodcast-library',
      'version': 1,
      'created_at': formatTime(now),
      'podcasts': 2,
    });
    final doc = rows[1]['podcast'];
    expect(doc['ambiguous_guids'], hasLength(1));
    expect(doc['aliases'], ['$url/redirect']);
    expect(doc['show_in_new_episodes'], isFalse);
    expect(doc['episodes'].map((e) => e['title']), ['Current', 'Čaj 🫖', 'B']);
    String normalized(List<Map<String, dynamic>> lines) {
      final mapping = <int, int>{};
      for (final row in lines) {
        if (row['podcast'] == null) continue;
        for (final e in row['podcast']['episodes']) {
          mapping[e['id'] as int] = mapping.length;
          e.remove('id');
        }
      }
      for (final s in lines[lines.length - 2]['states']) {
        s['episode_id'] = mapping[s['episode_id']];
      }
      final queue = lines.last['queue'];
      queue['episode_ids'] = [
        for (final id in queue['episode_ids']) mapping[id],
      ];
      return jsonEncode(lines);
    }

    for (var i = 1; i <= 2; i++) {
      final uuid = store.meta(MetaKey.serverId);
      final oldIds = (await store.db.query(
        'local_episodes',
        columns: ['id'],
      )).map((r) => r['id']).toSet();
      final oldPodcasts = library.podcasts.map((p) => p.id).toSet();
      expect(await sync.restoreBackup(file, confirm), isTrue);
      expect(confirmations, i);
      expect(stops, 2 * i);
      expect(store.meta(MetaKey.serverId), isNot(uuid));
      final copy = await store.load();
      expect(copy.episodes.any((e) => oldIds.contains(e.id)), isFalse);
      expect(copy.podcasts.any((p) => oldPodcasts.contains(p.id)), isFalse);
      final e = library.inProgress.single;
      expect(library.queue.single.id, e.id);
      expect((await sync.api.searchPodcast(e.podcastId, 'zluta reka')), [e.id]);
      expect(await library.description(e.id), 'Žlutá řeka 🌊');
      expect(library.stateOf(e.id).durationMs, 3600000);
      expect(library.stateOf(e.id).positionMs, 600000);
      expect(copy.queue!.episodeIds, hasLength(2));
      expect(
        normalized(decode(await sync.saveBackup())),
        normalized(decode(file)),
      );
      expect(
        (await store.db.query('local_podcasts'))
            .every((r) => r['next_refresh_at'] == 0),
        isTrue,
      );
    }
  });

  test(
    'playback restarted during a restore goes on in the new library',
    () async {
      final player = await openSilentPlayer(SilentEngine(), library, sync);
      final old = library.inProgress.single.id;
      await player.play(old);
      final stopped = restartAfterStop(player, sync);
      await sync.restoreBackup(file, confirm);
      expect(stopped, [old, old]);
      expect(player.current, isNull);
      await player.resume();
      expect(player.current!.id, library.inProgress.single.id);
    },
  );

  test(
    'declining a checked backup never touches the player or database',
    () async {
      expect(
        await sync.restoreBackup(file, (date, count) async => false),
        isFalse,
      );
      expect(stops, 0);
      expect(await dump(store.db), original);
    },
  );

  test(
    'truncation on each line or in the stream is refused before confirmation',
    () async {
      final rows = decode(file);
      for (final bytes in [
        for (var i = 0; i < rows.length; i++) encode(rows.take(i).toList()),
        for (final n in [0, 1, file.length ~/ 2, file.length * 9 ~/ 10])
          Uint8List.sublistView(file, 0, n),
        Uint8List.fromList(file)..[file.length - 8] ^= 1,
        Uint8List.fromList(utf8.encode(jsonEncode(rows))),
        Uint8List.fromList(gzip.encode([255, 10])),
        Uint8List.fromList(
          gzip.encode(utf8.encode(' ' * (8 * 1024 * 1024 + 1) + '{}')),
        ),
      ]) {
        await expectLater(
          sync.restoreBackup(bytes, confirm),
          throwsA(anything),
        );
      }
      expect(confirmations, 0);
      expect(stops, 0);
      expect(await dump(store.db), original);
    },
  );
  test('the end of a longer file that a backup overwrote is ignored', () async {
    for (final rest in [
      [0],
      file.sublist(file.length ~/ 2),
      file,
    ]) {
      final bytes = Uint8List.fromList([...file, ...rest]);
      expect(await sync.restoreBackup(bytes, confirm), isTrue);
    }
    expect(decode(await sync.saveBackup()), hasLength(5));
  });

  test('a backup that could not be restored is not saved', () async {
    await store.db.update('local_episodes', {'enclosure_url': 'broken'});
    await expectLater(sync.saveBackup(), throwsFormatException);
  });

  test(
    'unknown versions and malformed records do not replace the library',
    () async {
      final newer = decode(file);
      newer.first['version'] = 2;
      await expectLater(
        sync.restoreBackup(encode(newer), confirm),
        throwsA(isA<BackupTooNew>()),
      );
      for (final damage in <void Function(List<Map<String, dynamic>>)>[
        (r) => r.first['format'] = 'other',
        (r) => r.first['created_at'] = 'broken',
        (r) => r.first['podcasts'] = 7,
        (r) => r[1]['podcast']['feed_url'] = 'file:///invalid',
        (r) => r[1]['podcast']['aliases'] = ['invalid'],
        (r) => r[1]['podcast']['ambiguous_guids'] = ['xyz'],
        (r) => r[1]['podcast']['episodes'][0]['title'] = null,
        (r) => r[1]['podcast']['episodes'][0]['feed_order'] = null,
        (r) => r[1]['podcast']['episodes'][1]['id'] =
            r[1]['podcast']['episodes'][0]['id'],
        (r) => r[1]['podcast']['episodes'][0]['enclosure_url'] = 'invalid',
        (r) => r[3]['states'][0]['status'] = 'other',
        (r) => r[3]['states'][0]['position_ms'] = -1,
        (r) => r[3]['states'][0]['episode_id'] = 5,
        (r) => r.insert(3, r[3]),
        (r) => r.last['queue']['episode_ids'] = [7],
        (r) => r.last['queue'] = [],
        (r) => r.last = {'other': null},
      ]) {
        final rows = decode(file);
        damage(rows);
        await expectLater(
          sync.restoreBackup(encode(rows), confirm),
          throwsA(anything),
        );
      }
      expect(confirmations, 0);
      expect(stops, 0);
      expect(await dump(store.db), original);
    },
  );
  test('large documents split between episodes and restore in feed order', () async {
    final text = 'řeka 🫖' * 1000;
    items = [
      for (var i = 0; i < 155; i++)
        '<item><title>Čaj $i</title><description>$text</description><enclosure url="/new/$i"/></item>',
    ].join();
    await sync.api.refreshPodcast(podcast);
    final bytes = await sync.saveBackup();
    final rows = decode(bytes);
    expect(rows.length, greaterThan(5));
    for (final row in rows.skip(1).take(rows.length - 3)) {
      expect(
        utf8.encode(jsonEncode(row['podcast'])).length,
        lessThan(900 * 1024),
      );
    }
    await sync.restoreBackup(bytes, confirm);
    final p = library.podcasts.firstWhere((p) => p.feedUrl == '$url/studio');
    final list = library.episodesOf(p.id);
    expect(list, hasLength(158));
    expect(list.first.title, 'Čaj 0');
    expect(list[154].title, 'Čaj 154');
    expect(await library.description(list[154].id), text);
  });

  test('states that need several lines are all restored', () async {
    items = [
      for (var i = 0; i < 4100; i++)
        '<item><title>$i</title><enclosure url="/many/$i"/></item>',
    ].join();
    final many = await library.subscribe('$url/many');
    await library.applyRemote([
      for (final e in library.episodesOf(many.id))
        EpisodeState(
          episodeId: e.id,
          positionMs: 0,
          status: EpisodeStatus.dismissed,
          updatedAt: now,
        ),
    ], null);
    final bytes = await sync.saveBackup();
    expect(decode(bytes).where((row) => row['states'] != null), hasLength(3));
    expect(await sync.restoreBackup(bytes, (_, _) async => true), isTrue);
    expect(
      library.states.where((s) => s.status == EpisodeStatus.dismissed),
      hasLength(4100),
    );
    expect(library.inProgress, hasLength(1));
    expect(library.queue, hasLength(1));
  });

  test(
    'a hidden subscription retains its archive when subscribed again',
    () async {
      final extra = library.podcasts.firstWhere(
        (p) => p.feedUrl == '$url/extra',
      );
      await library.unsubscribe(extra.id);
      expect((await sync.api.podcasts())!.value, hasLength(1));
      await sync.restoreBackup(await sync.saveBackup(), confirm);
      expect((await sync.api.podcasts())!.value, hasLength(1));
      items = '<item><title>New</title><enclosure url="/new"/></item>';
      final back = await library.subscribe(extra.feedUrl);
      expect(library.episodesOf(back.id).single.title, 'Current');
    },
  );

  test('a database failure rolls back restore, then a retry works', () async {
    await store.db.execute(
      "CREATE TRIGGER broken BEFORE INSERT ON local_episodes BEGIN SELECT RAISE(ABORT, 'full'); END",
    );
    final old = sync.api;
    await expectLater(sync.restoreBackup(file, confirm), throwsA(anything));
    expect(await dump(store.db), original);
    expect(sync.api, same(old));
    await store.db.execute('DROP TRIGGER broken');
    expect(await sync.restoreBackup(file, confirm), isTrue);
  });

  test('an empty library ends with a null queue', () async {
    final empty = encode([
      {...decode(file).first, 'podcasts': 0},
      {'queue': null},
    ]);
    expect(
      await sync.restoreBackup(empty, (_, count) async => count == 0),
      isTrue,
    );
    expect(decode(await sync.saveBackup()), decode(empty));
    expect(library.podcasts, isEmpty);
  });

  test(
    'a running feed refresh cannot write over the restored library',
    () async {
      final old = sync.api;
      started = Completer<void>();
      gate = Completer<void>();
      final waiting = expectLater(
        old.refreshPodcast(podcast),
        throwsA(anyOf(isA<ApiException>(), isA<OfflineException>())),
      );
      await started!.future;
      expect(await sync.restoreBackup(file, confirm), isTrue);
      gate!.complete();
      await waiting;
      expect(sync.api, isNot(same(old)));
      expect(library.inProgress.single.title, 'Čaj 🫖');
      expect((await store.db.query('local_episodes')), hasLength(4));
    },
  );
}

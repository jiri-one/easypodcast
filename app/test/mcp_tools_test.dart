import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/mcp/errors.dart';
import 'package:easypodcast/mcp/journal.dart';
import 'package:easypodcast/mcp/podcast_tools.dart';
import 'package:easypodcast/mcp/server.dart';
import 'package:easypodcast/ui/podcast_search.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'data/fake_server.dart';

const _desktopToken = 'synthetic-desktop-token';
const _serverUrl = 'https://podcasts.example.test';
const _unknown = 99999;

void main() {
  setUpAll(sqfliteFfiInit);
  late TestClock clock;
  late FakeServer server;
  late _McpApi api;
  late ChangeJournal journal;
  late PodcastTools tools;
  late File journalFile;

  setUp(() async {
    final temporary = await Directory.systemTemp.createTemp(
      'podcast-mcp-tools-',
    );
    addTearDown(() => temporary.delete(recursive: true));
    clock = TestClock();
    server = FakeServer(clock);
    api = _McpApi(server)..token = _desktopToken;
    journalFile = File(path.join(temporary.path, 'mcp', 'journal.sqlite'));
    journal = ChangeJournal(journalFile.path);
    addTearDown(journal.close);
    tools = PodcastTools(
      api: api,
      serverUrl: _serverUrl,
      journal: journal,
      clock: clock.call,
      token: _desktopToken,
    );
  });

  Future<Json> call(String name, [Json args = const {}]) =>
      tools.call(name, args);
  Future<List<Json>> changes() async =>
      _rows(await call('changes_list'), 'changes');
  Future<Json> mark(List<int> ids, String status, {bool older = false}) => call(
    'episode_update',
    {'episodeIds': ids, 'status': status, if (older) 'andOlder': true},
  );
  Future<Json> undo(int id) => call('change_undo', {'changeId': id});
  Future<Json> changeFeed(int id, String url) =>
      call('podcast_change_feed', {'podcastId': id, 'feedUrl': url});
  Future<Json> queue(List<int> ids, {String? expected}) =>
      call('queue_set', {'episodeIds': ids, 'expectedUpdatedAt': expected});

  void seedState(
    int id, {
    int position = 0,
    EpisodeStatus status = EpisodeStatus.none,
    int? duration,
    DateTime? time,
  }) {
    server.push([
      EpisodeState(
        episodeId: id,
        positionMs: position,
        status: status,
        durationMs: duration,
        updatedAt: time ?? clock(),
      ),
    ], null);
  }

  test(
    'podcasts sort by played count, folded case and ID and expose plain detail',
    () async {
      server.addPodcast(7, 'Further Fields');
      final played = server.addEpisodes(7, 1).single;
      seedState(played, status: EpisodeStatus.played);
      server.addPodcast(3, 'amber roads');
      server.addPodcast(1, 'Amber Roads');
      server.addPodcast(2, 'Garden Radio', subscribed: false);
      seedState(server.addEpisodes(2, 1).single, position: 18000);
      server.addPodcast(4, 'Hidden Signals', subscribed: false);

      expect(_ids(await call('podcast_list'), 'podcasts'), [7, 1, 3]);
      expect(
        _ids(
          await call('podcast_list', {'includeUnsubscribed': true}),
          'podcasts',
        ),
        [7, 1, 3, 2],
      );
      final podcast =
          (await call('podcast_get', {'podcastId': 7}))['podcast'] as Json;
      expect(podcast, {
        'id': 7,
        'title': 'Further Fields',
        'author': '',
        'description': '',
        'feedUrl': 'https://feeds.example.test/7.xml',
        'link': null,
        'subscribed': true,
        'showInNewEpisodes': true,
        'episodeCount': 1,
        'playedCount': 1,
        'lastSuccessAt': null,
        'lastError': null,
      });
      for (final (name, args) in [
        ('podcast_get', {'podcastId': 4}),
        ('podcast_unsubscribe', {'podcastId': 4}),
        ('podcast_update', {'podcastId': 4, 'showInNewEpisodes': false}),
      ]) {
        await expectLater(
          call(name, args),
          throwsA(
            _failure('not_found').having(
              (error) => describeError(error).message,
              'restore instructions',
              allOf(contains('podcast_subscribe'), contains('change_undo')),
            ),
          ),
        );
      }
    },
  );

  test(
    'episode labels use the inclusive date cutoff and exact position threshold',
    () async {
      server.addPodcast(1, 'Garden Radio');
      final cutoff = clock().subtract(const Duration(days: 30));
      final ids = server.addEpisodes(1, 7, firstPublished: cutoff);
      final episodes = server.listEpisodes(1)!;
      void setDate(int id, DateTime? date) {
        final index = episodes.indexWhere((episode) => episode.id == id);
        episodes[index] = _episode(episodes[index], publishedAt: date);
      }

      setDate(ids[1], cutoff.subtract(const Duration(milliseconds: 1)));
      setDate(ids[2], null);
      seedState(ids[0], position: 9999, duration: 12399);
      seedState(ids[3], position: 10000, duration: 40000);
      seedState(ids[4], status: EpisodeStatus.played);
      seedState(ids[5], status: EpisodeStatus.dismissed);
      final result = await call('episode_list', {'podcastId': 1});
      final summaries = {
        for (final row in _rows(result, 'episodes')) row['id']: row,
      };
      expect(ids.map((id) => summaries[id]!['status']), [
        'new',
        'unplayed',
        'unplayed',
        'inProgress',
        'played',
        'dismissed',
        'new',
      ]);
      expect(summaries[ids[0]], containsPair('durationSeconds', 12));
      expect(summaries[ids[0]], containsPair('positionSeconds', 9));
      expect(
        summaries[ids[0]],
        containsPair('publishedAt', formatTime(cutoff)),
      );
      final newOnly = await call('new_episodes_list');
      expect(_ids(newOnly), [ids[6], ids[0]]);
    },
  );

  test(
    'episode lists filter before paging and episode detail has no link',
    () async {
      server.addPodcast(1, 'Garden Radio');
      final [first, second, third] = server.addEpisodes(1, 3);
      seedState(second, status: EpisodeStatus.played);
      final args = {
        'podcastId': 1,
        'status': ['unplayed'],
        'limit': 1,
      };
      final page = await call('episode_list', args);
      expect(_ids(page), [third]);
      expect(page['nextOffset'], 1);
      final last = await call('episode_list', {...args, 'offset': 1});
      expect(_ids(last), [first]);
      expect(last.containsKey('nextOffset'), isFalse);
      final detail =
          (await call('episode_get', {'episodeId': first}))['episode'] as Json;
      expect(detail['description'], 'About episode $first');
      expect(detail['enclosureUrl'], 'https://media.example.test/$first.mp3');
      expect(detail['podcastTitle'], 'Garden Radio');
      expect(detail.containsKey('link'), isFalse);
      await expectLater(
        call('episode_get', {'episodeId': _unknown}),
        throwsA(_failure('not_found')),
      );
    },
  );

  test('directory search trims, caps, validates and reports an unavailable directory', () async {
    api.directory = List.generate(
      26,
      (index) => (
        feedUrl: 'https://directory.example.test/$index.xml',
        title: 'The Orchard $index',
        author: 'The Orchard Studio',
        imageUrl: null,
        subscribed: index == 0,
      ),
    );
    final result = await call('directory_search', {'query': '  orchard  '});
    expect(api.directoryQuery, 'orchard');
    final podcasts = _rows(result, 'podcasts');
    expect(podcasts, hasLength(25));
    expect(podcasts.first, {
      'feedUrl': 'https://directory.example.test/0.xml',
      'title': 'The Orchard 0',
      'author': 'The Orchard Studio',
      'subscribed': true,
    });
    for (final query in [' A ', 'f' * 201]) {
      await expectLater(
        call('directory_search', {'query': query}),
        throwsA(_failure('invalid_input')),
      );
    }
    api.directoryError = ApiException(404, 'disabled');
    await expectLater(
      call('directory_search', {'query': 'orchard'}),
      throwsA(_failure('server')),
    );
  });

  test('episode search keeps title and description results and sends the played filter', () async {
    server.addPodcast(1, 'Garden Radio');
    server.addPodcast(2, 'Hidden Signals', subscribed: false);
    final [titleId, descriptionId, bothId, mixedId] = server.addEpisodes(1, 4);
    final excludedId = server.addEpisodes(2, 1).single;
    final list = server.listEpisodes(1)!;
    list[3] = _episode(
      list[3],
      title: 'Příliš tiché lesy',
      publishedAt: list[3].publishedAt,
    );
    list[1] = _episode(
      list[1],
      title: 'Tiché lesy',
      publishedAt: list[1].publishedAt,
    );
    list[0] = _episode(
      list[0],
      title: 'Tiché cesty',
      publishedAt: list[0].publishedAt,
    );
    server.descriptions[descriptionId] = 'Tiché lesy v zimě';
    server.descriptions[bothId] = 'Tiché lesy';
    server.descriptions[mixedId] = 'Cesty přes lesy';
    server.descriptions[excludedId] = 'Tiché lesy';
    seedState(titleId, status: EpisodeStatus.played);
    seedState(excludedId, status: EpisodeStatus.played);
    final args = {'query': '  TICHE lesy  '};
    final global = await call('episode_search', args);
    expect(api.playedFilter, isNull);
    expect(_ids(global), [bothId, titleId, mixedId, descriptionId]);
    expect(_rows(global, 'episodes').map((row) => row['match']), [
      'title',
      'title',
      'description',
      'description',
    ]);
    expect(
      _ids(
        await call('episode_search', {
          ...args,
          'status': ['played'],
        }),
      ),
      [titleId],
    );
    expect(api.playedFilter, isTrue);
    expect(
      _ids(
        await call('episode_search', {
          ...args,
          'status': ['unplayed'],
        }),
      ),
      [bothId, mixedId, descriptionId],
    );
    expect(api.playedFilter, isFalse);
    expect(_ids(await call('episode_search', {...args, 'podcastId': 1})), [
      bothId,
      titleId,
      mixedId,
      descriptionId,
    ]);
    expect(api.searchedPodcast, 1);
    server.addEpisodes(2, 200);
    expect(
      _rows(
        await call('episode_search', {'query': 'episode', 'podcastId': 2}),
        'episodes',
      ),
      hasLength(200),
    );
    await expectLater(
      call('episode_search', {'query': ' x '}),
      throwsA(_failure('invalid_input')),
    );
  });

  test('episode updates keep measured duration and skip played and unchanged states', () async {
    server.addPodcast(1, 'Garden Radio');
    final [played, dismissed, started, noState] = server.addEpisodes(1, 4);
    seedState(played, status: EpisodeStatus.played);
    seedState(dismissed, status: EpisodeStatus.dismissed);
    seedState(started, position: 17325, duration: 90000);

    final result = await mark([
      played,
      dismissed,
      started,
      _unknown,
    ], 'dismissed');
    expect(result, {
      'changeId': isA<int>(),
      'updated': [started],
      'unchanged': [dismissed],
      'skipped': [
        {'episodeId': played, 'reason': 'played'},
      ],
      'notFound': [_unknown],
    });
    expect(server.states[played]!.isPlayed, isTrue);
    expect(server.states[started]!.durationMs, 90000);
    expect(server.states[started]!.positionMs, 0);
    expect(
      server.states[started]!.updatedAt,
      clock().add(const Duration(milliseconds: 1)),
    );
    final restored = await mark([started, noState, _unknown], 'unplayed');
    expect(restored['updated'], [started]);
    expect(restored['unchanged'], [noState]);
    expect(restored['notFound'], [_unknown]);
    expect(server.states[started]!.isNew, isTrue);
    final noOp = await mark([played], 'played');
    expect(noOp['unchanged'], [played]);
    expect(noOp.containsKey('changeId'), isFalse);
    expect(api.pushCalls, 2);
  });

  test('an echo lost to a newer change skips that episode and journals only applied states', () async {
    server.addPodcast(1, 'Garden Radio');
    final [won, lost] = server.addEpisodes(1, 2);
    api.beforePush = () async {
      seedState(
        lost,
        position: 24200,
        time: clock().add(const Duration(seconds: 1)),
      );
    };
    final result = await mark([won, lost], 'played');
    expect(result['updated'], [won]);
    expect(result['skipped'], [
      {'episodeId': lost, 'reason': 'changedElsewhere'},
    ]);
    final entry = journal.get(
      jsonEncode([_serverUrl, server.serverId]),
      result['changeId'] as int,
    )!;
    expect(entry.steps.map((step) => step.id), [won]);
    expect(server.states[lost]!.positionMs, 24200);
  });

  test('a wholly lost or unknown update leaves no recorded change', () async {
    server.addPodcast(1, 'Garden Radio');
    final id = server.addEpisodes(1, 1).single;
    api.beforePush = () async {
      seedState(
        id,
        position: 31000,
        time: clock().add(const Duration(seconds: 1)),
      );
    };
    final result = await mark([id, _unknown], 'played');
    expect(result['updated'], isEmpty);
    expect(result['notFound'], [_unknown]);
    expect(result.containsKey('changeId'), isFalse);
    expect(await changes(), isEmpty);
  });

  test('future stamps report clock and cancel an unapplied change', () async {
    server.addPodcast(1, 'Garden Radio');
    final id = server.addEpisodes(1, 1).single;
    final ahead = PodcastTools(
      api: api,
      journal: journal,
      serverUrl: _serverUrl,
      clock: () => clock().add(const Duration(hours: 25)),
      token: _desktopToken,
    );
    await expectLater(
      ahead.call('episode_update', {
        'episodeIds': [id],
        'status': 'played',
      }),
      throwsA(_failure('clock')),
    );
    expect(server.states, isEmpty);
    expect(await changes(), isEmpty);
  });

  test(
    'a mixed future reply reports clock and retains confirmed steps',
    () async {
      server.addPodcast(1, 'Garden Radio');
      final [won, future] = server.addEpisodes(1, 2);
      seedState(
        future,
        time: clock().add(const Duration(hours: 24)),
        position: 21000,
      );
      await expectLater(
        mark([won, future], 'played'),
        throwsA(
          _failure('clock').having(
            (error) => describeError(error).details['changeId'],
            'applied change ID',
            isA<int>(),
          ),
        ),
      );
      expect(server.states[won]!.isPlayed, isTrue);
      expect(server.states[future]!.positionMs, 21000);
      expect((await changes()).single['summary'], '1 episode state');
    },
  );

  test(
    'a 409 and a changed identity between reads discard all cached data',
    () async {
      server.addPodcast(1, 'Garden Radio');
      final id = server.addEpisodes(1, 1).single;
      await call('episode_list', {'podcastId': 1});
      final scope = jsonEncode([_serverUrl, server.serverId]);
      api.beforePush = () async => server.serverId = 'replacement';
      await expectLater(
        mark([id], 'played'),
        throwsA(_failure('server_changed')),
      );
      expect(journal.recent(scope, 50), isEmpty);
      expect(server.states, isEmpty);
      api.beforePush = null;
      await call('episode_list', {'podcastId': 1});
      expect(api.episodesCalls[1], 2);
      server.serverId = 'second-replacement';
      await expectLater(
        call('podcast_update', {'podcastId': 1, 'showInNewEpisodes': false}),
        throwsA(_failure('server_changed')),
      );
      expect(api.podcastUpdates, 0);
      await call('episode_list', {'podcastId': 1});
      expect(api.episodesCalls[1], 3);
      server.serverId = 'third-replacement';
      await expectLater(
        call('changes_list'),
        throwsA(_failure('server_changed')),
      );
      final change = await call('podcast_update', {
        'podcastId': 1,
        'showInNewEpisodes': false,
      });
      var swaps = 0;
      api.beforePodcasts = () async => server.serverId = 'swap-${swaps++}';
      for (final (tool, args) in [
        ('change_undo', {'changeId': change['changeId']}),
        ('podcast_unsubscribe', {'podcastId': 1}),
        ('podcast_update', {'podcastId': 1, 'showInNewEpisodes': true}),
        ('podcast_refresh', {'podcastId': 1}),
        ('podcast_subscribe', {'feedUrl': 'https://feeds.example.test/2.xml'}),
      ]) {
        await expectLater(
          call(tool, args),
          throwsA(_failure('server_changed')),
          reason: tool,
        );
      }
      expect(api.unsubscriptions + api.subscriptions, 0);
      expect(api.podcastUpdates, 1);
      expect(api.refreshedPodcast, isNull);
    },
  );

  test('read caches revalidate ETags and only fetch changed episode versions four at a time', () async {
    for (var id = 1; id <= 7; id++) {
      server.addPodcast(id, 'Garden Radio $id');
      server.addEpisodes(id, 1, firstPublished: clock());
    }
    var pending = 0;
    var peak = 0;
    api.beforeEpisodes = (_) async {
      pending++;
      if (pending > peak) peak = pending;
      await Future<void>.delayed(Duration.zero);
      pending--;
    };
    await call('new_episodes_list', {'limit': 1});
    expect(peak, 4);
    final etagCalls = api.podcastsCalls;
    final next = await call('new_episodes_list', {'limit': 1, 'offset': 1});
    expect(next['nextOffset'], 2);
    expect(api.podcastsCalls, etagCalls + 1);
    expect(api.stateNotModified, 1);
    expect(api.episodesCalls.values, everyElement(1));
    server.addEpisodes(1, 0);
    await call('new_episodes_list');
    expect(api.episodesCalls[1], 2);
    expect(api.episodesNotModified[1], 1);
    expect(api.episodesCalls[2], 1);
  });

  test('andOlder uses feed order and excludes started and queued episodes in one change', () async {
    server.addPodcast(1, 'Garden Radio');
    final [oldest, played, queued, started, boundary, newer] = server
        .addEpisodes(1, 6);
    seedState(played, status: EpisodeStatus.played);
    seedState(started, position: 10000);
    server.push([], QueueState(episodeIds: [queued], updatedAt: clock()));
    final result = await mark([boundary], 'dismissed', older: true);
    expect(result['updated'], [boundary, oldest]);
    expect(api.pushCalls, 1);
    expect((await changes()).single['changeId'], result['changeId']);
    expect(server.states[played]!.isPlayed, isTrue);
    expect(server.states[started]!.isInProgress, isTrue);
    expect(server.states[queued], isNull);
    expect(server.states[newer], isNull);
    await undo(result['changeId'] as int);
    expect(server.states[boundary]!.isNew, isTrue);
    expect(server.states[oldest]!.isNew, isTrue);
    expect((await mark([started], 'dismissed', older: true))['skipped'], [
      {'episodeId': started, 'reason': 'started'},
    ]);
    expect((await mark([queued], 'dismissed', older: true))['skipped'], [
      {'episodeId': queued, 'reason': 'queued'},
    ]);
    for (final (ids, status) in [
      ([oldest, boundary], 'dismissed'),
      ([oldest], 'played'),
    ]) {
      await expectLater(
        mark(ids, status, older: true),
        throwsA(_failure('invalid_input')),
      );
    }
  });

  test(
    'andOlder accepts 5000 candidates and rejects more before sending',
    () async {
      server.addPodcast(1, 'Garden Radio');
      final ids = server.addEpisodes(1, 5001);
      await expectLater(
        mark([ids.last], 'dismissed', older: true),
        throwsA(_failure('invalid_input')),
      );
      expect(api.pushCalls, 0);
      expect(await changes(), isEmpty);
      final result = await mark(
        [ids[ids.length - 2]],
        'dismissed',
        older: true,
      );
      expect(result['updated'], hasLength(5000));
    },
  );

  test(
    'queue conflicts before writing and keeps resets when a newer queue wins',
    () async {
      server.addPodcast(1, 'Garden Radio');
      final [finished, other] = server.addEpisodes(1, 2);
      seedState(finished, status: EpisodeStatus.dismissed, duration: 57000);
      server.push([], QueueState(episodeIds: [other], updatedAt: clock()));
      await expectLater(queue([finished]), throwsA(_failure('conflict')));
      await expectLater(queue([]), throwsA(_failure('conflict')));
      expect(api.pushCalls, 0);

      api.beforePush = () async => server.push(
        [],
        QueueState(
          episodeIds: [other],
          updatedAt: clock().add(const Duration(seconds: 1)),
        ),
      );
      await expectLater(
        queue([finished], expected: formatTime(clock())),
        throwsA(
          _failure('conflict').having(
            (error) => describeError(error).details['changeId'],
            'reset change ID',
            isA<int>(),
          ),
        ),
      );
      expect(server.queue!.episodeIds, [other]);
      expect(server.states[finished]!.isNew, isTrue);
      expect(server.states[finished]!.durationMs, 57000);
      expect((await changes()).single['summary'], '1 episode state');
    },
  );

  test('queue_set resets newly queued finished episodes and journals around unknown IDs', () async {
    server.addPodcast(1, 'Garden Radio');
    final [finished, second] = server.addEpisodes(1, 2);
    seedState(finished, status: EpisodeStatus.played, duration: 60260);
    expect(await call('queue_get'), {'episodes': [], 'updatedAt': null});
    final result = await queue([second, _unknown, finished]);
    expect(_ids(result), [second, finished]);
    expect(result['reset'], [finished]);
    expect(result['dropped'], isEmpty);
    expect(result['notFound'], [_unknown]);
    expect(result['changeId'], isA<int>());
    expect(api.pushCalls, 1);
    expect(api.pushedQueues.single!.episodeIds, [second, _unknown, finished]);
    expect(server.queue!.episodeIds, [second, finished]);
    expect(server.states[finished]!.durationMs, 60260);
    final reversed = await undo(result['changeId'] as int);
    expect(server.queue!.episodeIds, isEmpty);
    expect(
      server.queue!.updatedAt.isAfter(
        DateTime.parse(result['updatedAt'] as String),
      ),
      isTrue,
    );
    expect(server.states[finished]!.isPlayed, isTrue);
    await undo(reversed['changeId'] as int);
    expect(server.queue!.episodeIds, [second, finished]);
    expect(server.states[finished]!.isNew, isTrue);
  });

  test(
    'queue drops an episode another Device finished after queue_get',
    () async {
      server.addPodcast(1, 'Garden Radio');
      final [finishing, next] = server.addEpisodes(1, 2);
      server.push(
        [],
        QueueState(episodeIds: [finishing, next], updatedAt: clock()),
      );
      final device = await Device.open(server);
      addTearDown(device.close);
      await device.loginAndStart('finishing-device');
      final before = await call('queue_get');
      expect(_ids(before), [finishing, next]);
      clock.advance(const Duration(seconds: 1));
      await device.library.markPlayed(finishing);
      await device.sync.whenIdle();
      expect(server.states[finishing]!.isPlayed, isTrue);
      expect(formatTime(server.queue!.updatedAt), before['updatedAt']);

      final after = await queue([
        next,
        finishing,
      ], expected: before['updatedAt'] as String);
      expect(_ids(after), [next]);
      expect(after['dropped'], [finishing]);
      expect(after['reset'], isEmpty);
      expect(server.states[finishing]!.isPlayed, isTrue);
      expect(server.queue!.episodeIds, [next]);
    },
  );

  test('subscribe resolves aliases by ID and journals new subscriptions and resubscriptions', () async {
    server.addPodcast(1, 'Garden Radio');
    final historic = server.addEpisodes(1, 1).single;
    seedState(historic, status: EpisodeStatus.played);
    const alias = 'https://feeds.example.test/alias.xml';
    api.aliases[alias] = 'https://feeds.example.test/1.xml';
    final already = await call('podcast_subscribe', {'feedUrl': alias});
    expect(already['alreadySubscribed'], isTrue);
    expect(already.containsKey('changeId'), isFalse);
    expect(api.subscriptions, 1);
    expect(await changes(), isEmpty);

    final removed = await call('podcast_unsubscribe', {'podcastId': 1});
    expect(removed['changeId'], isA<int>());
    expect(server.states[historic]!.isPlayed, isTrue);
    final noOp = await call('podcast_unsubscribe', {'podcastId': 1});
    expect(noOp['unchanged'], isTrue);
    expect(api.unsubscriptions, 1);
    final restored = await call('podcast_subscribe', {'feedUrl': alias});
    expect(restored['alreadySubscribed'], isFalse);
    expect(restored['changeId'], isA<int>());
    final added = await call('podcast_subscribe', {
      'feedUrl': 'https://feeds.example.test/42.xml',
    });
    expect(added['alreadySubscribed'], isFalse);
    expect(added['changeId'], isA<int>());
    expect((added['podcast'] as Json)['id'], 42);
    expect(await changes(), hasLength(3));
  });

  test('undo and undo again work after a podcast with no states disappears from the catalogue', () async {
    final subscribed = await call('podcast_subscribe', {
      'feedUrl': 'https://feeds.example.test/9.xml',
    });
    final unsubscribed = await call('podcast_unsubscribe', {'podcastId': 9});
    expect(
      _ids(
        await call('podcast_list', {'includeUnsubscribed': true}),
        'podcasts',
      ),
      isEmpty,
    );
    final undoUnsubscribe = await undo(unsubscribed['changeId'] as int);
    expect(_ids(await call('podcast_list'), 'podcasts'), [9]);
    final undoneAgain = await undo(undoUnsubscribe['changeId'] as int);
    expect(_ids(await call('podcast_list'), 'podcasts'), isEmpty);
    expect(undoneAgain['reverses'], undoUnsubscribe['changeId']);
    expect((await changes()).first['reverses'], undoUnsubscribe['changeId']);
    expect(subscribed['alreadySubscribed'], isFalse);
  });

  test('visibility update is a no-op for the same value and is undoable for a missing podcast', () async {
    server.addPodcast(1, 'Garden Radio');
    final args = {'podcastId': 1, 'showInNewEpisodes': false};
    final hidden = await call('podcast_update', args);
    expect((hidden['podcast'] as Json)['showInNewEpisodes'], isFalse);
    expect((await call('podcast_update', args))['unchanged'], isTrue);
    expect(api.podcastUpdates, 1);
    server.setSubscribed(1, false);
    final restored = await undo(hidden['changeId'] as int);
    server.setSubscribed(1, true);
    expect(server.listPodcasts().single.showInNewEpisodes, isTrue);
    await undo(restored['changeId'] as int);
    expect(server.listPodcasts().single.showInNewEpisodes, isFalse);
  });

  test('podcast_change_feed is listed with its required arguments', () async {
    final input = StreamController<List<int>>();
    final output = StreamController<List<int>>.broadcast();
    final mcp = EasyPodcastMcp(input: input.stream, output: output.sink);
    addTearDown(mcp.shutdown);
    addTearDown(input.close);

    final tool = (await mcp.listTools()).tools.singleWhere(
      (tool) => tool.name == 'podcast_change_feed',
    );
    expect(tool.toolAnnotations?.readOnlyHint, isFalse);
    expect(tool.toolAnnotations?.destructiveHint, isTrue);
    final schema = tool.inputSchema;
    expect(schema.required, unorderedEquals(['podcastId', 'feedUrl']));
    expect(schema.additionalProperties, isFalse);
    expect(schema.properties, {
      'podcastId': {
        'type': 'integer',
        'minimum': 1,
        'description': 'Podcast ID from podcast_list or podcast_subscribe.',
      },
      'feedUrl': {
        'type': 'string',
        'minLength': 1,
        'description': 'New HTTP or HTTPS feed URL.',
      },
    });
  });

  test('an unchanged feed address leaves no journal entry', () async {
    final podcast = server.addPodcast(1, 'Garden Radio');
    final same = await changeFeed(1, ' ${podcast.feedUrl} ');
    expect(same['unchanged'], isTrue);
    expect(same['changeId'], isNull);
    expect((same['podcast'] as Json)['feedUrl'], podcast.feedUrl);
    expect(api.feedChanges, isEmpty);

    final alias = '${podcast.feedUrl}#section';
    api.aliases[alias] = podcast.feedUrl;
    final normalized = await changeFeed(1, alias);
    expect(normalized['unchanged'], isTrue);
    expect(normalized['changeId'], isNull);
    expect((normalized['podcast'] as Json)['feedUrl'], podcast.feedUrl);
    expect(api.feedChanges, [(1, alias)]);
    expect(await changes(), isEmpty);
  });

  test('invalid feed changes leave the journal empty', () async {
    const moved = 'https://feeds.example.test/moved.xml';
    server.addPodcast(1, 'Garden Radio');
    server.addPodcast(2, 'Hidden Signals', subscribed: false);
    seedState(server.addEpisodes(2, 1).single, position: 18000);
    await expectLater(
      changeFeed(1, '  '),
      throwsA(
        _failure('invalid_input').having(
          (error) => describeError(error).message,
          'message',
          'Enter a feed URL.',
        ),
      ),
    );
    await expectLater(
      changeFeed(2, moved),
      throwsA(
        _failure('not_found').having(
          (error) => describeError(error).message,
          'message',
          'Subscribe to the podcast before changing its feed.',
        ),
      ),
    );
    expect(api.feedChanges, isEmpty);

    const message = 'feed shares no episodes with this podcast';
    api.feedChangeError = ApiException(422, message);
    await expectLater(
      changeFeed(1, moved),
      throwsA(
        _failure(
          'invalid_input',
        ).having((error) => describeError(error).message, 'message', message),
      ),
    );
    api.feedChangeError = ApiException(404, 'not found');
    await expectLater(changeFeed(1, moved), throwsA(_failure('not_found')));
    expect(await changes(), isEmpty);
  });

  test(
    'a feed change and its undo journal the server’s returned addresses',
    () async {
      final podcast = server.addPodcast(1, 'Garden Radio');
      const moved = 'https://feeds.example.test/moved.xml';
      const canonical = 'https://feeds.example.test/renamed.xml';
      api.aliases[moved] = canonical;
      final result = await changeFeed(1, ' $moved ');
      expect((result['podcast'] as Json)['feedUrl'], canonical);
      expect(api.feedChanges, [(1, moved)]);
      final id = result['changeId'] as int;
      final scope = jsonEncode([_serverUrl, server.serverId]);
      expect(journal.get(scope, id)!.steps.single.toJson(), {
        'kind': 'feedUrl',
        'id': 1,
        'before': podcast.feedUrl,
        'after': canonical,
      });
      final listed = (await changes()).single;
      expect(listed['changeId'], id);
      expect(listed['summary'], 'feed URL');
      expect(jsonEncode(listed), isNot(contains('https://')));

      api.feedChangeError = ApiException(422, 'feed returned HTTP 410');
      await expectLater(
        undo(id),
        throwsA(
          _failure('invalid_input').having(
            (error) => describeError(error).message,
            'message',
            'feed returned HTTP 410',
          ),
        ),
      );
      expect((await changes()).single['reversedBy'], isNull);

      api.feedChangeError = null;
      const restored = 'https://feeds.example.test/restored.xml';
      api.aliases[podcast.feedUrl] = restored;
      final reverted = await undo(id);
      expect(reverted['reverses'], id);
      expect(api.feedChanges.skip(1), [
        (1, podcast.feedUrl),
        (1, podcast.feedUrl),
      ]);
      final undoStep = journal
          .get(scope, reverted['changeId'] as int)!
          .steps
          .single;
      expect(undoStep.before, canonical);
      expect(undoStep.after, restored);
      expect(server.listPodcasts().single.feedUrl, restored);
    },
  );

  test('feed undo refuses an intervening address change', () async {
    const moved = 'https://feeds.example.test/moved.xml';
    server.addPodcast(1, 'Garden Radio');
    final result = await changeFeed(1, moved);
    server.changeFeed(1, 'https://feeds.example.test/elsewhere.xml');
    await expectLater(
      undo(result['changeId'] as int),
      throwsA(
        _failure('conflict').having(
          (error) => describeError(error).details['steps'],
          'conflicting steps',
          [
            {'kind': 'feedUrl', 'podcastId': 1},
          ],
        ),
      ),
    );
    expect(api.feedChanges, [(1, moved)]);
    expect((await changes()).single['reversedBy'], isNull);
  });

  test('undo restores the complete old episode state and no prior record restores initial state', () async {
    server.addPodcast(1, 'Garden Radio');
    final [existing, initial] = server.addEpisodes(1, 2);
    seedState(existing, position: 23111, duration: 54321);
    final result = await mark([existing, initial], 'played');
    final reversed = await undo(result['changeId'] as int);
    expect(server.states[existing]!.positionMs, 23111);
    expect(server.states[existing]!.durationMs, 54321);
    expect(server.states[existing]!.isInProgress, isTrue);
    expect(server.states[initial]!.isNew, isTrue);
    expect(server.states[initial]!.durationMs, isNull);
    await undo(reversed['changeId'] as int);
    expect(server.states[existing]!.isPlayed, isTrue);
    expect(server.states[initial]!.isPlayed, isTrue);
  });

  test(
    'undo refuses every step when a later update changed one affected value',
    () async {
      server.addPodcast(1, 'Garden Radio');
      final ids = server.addEpisodes(1, 2);
      final result = await mark(ids, 'played');
      final id = result['changeId'] as int;
      clock.advance(const Duration(seconds: 2));
      seedState(ids.last, position: 43000);
      await expectLater(
        undo(id),
        throwsA(
          _failure('conflict').having(
            (error) => describeError(error).details['steps'],
            'conflicting steps',
            [
              {'kind': 'episode', 'episodeId': ids.last},
            ],
          ),
        ),
      );
      expect(api.pushCalls, 1);
      expect(server.states[ids.first]!.isPlayed, isTrue);
      expect((await changes()).single.containsKey('reversedBy'), isFalse);
    },
  );

  test('a rejected undo releases its reservation for a retry', () async {
    server.addPodcast(1, 'Garden Radio');
    final id = server.addEpisodes(1, 1).single;
    final change = (await mark([id], 'played'))['changeId'] as int;
    api.beforePush = () async => throw ApiException(403, 'rejected');
    await expectLater(undo(change), throwsA(_failure('server')));
    expect((await changes()).single.containsKey('reversedBy'), isFalse);
    api.beforePush = null;
    await undo(change);
    expect(server.states[id]!.isNew, isTrue);
  });

  test('refresh all returns its immediate status and a single refresh rereads the podcast', () async {
    server.addPodcast(1, 'Garden Radio');
    server.addPodcast(2, 'Hidden Signals', subscribed: false);
    api.progress = (running: true, done: 2, total: 5);
    expect(await call('podcast_refresh'), {
      'running': true,
      'done': 2,
      'total': 5,
    });
    expect(api.refreshStatusCalls, 0);
    expect(await call('podcast_refresh', {'podcastId': 1}), {
      'lastSuccessAt': formatTime(clock()),
      'lastError': null,
      'episodeCount': 1,
    });
    expect(api.refreshedPodcast, 1);
    await expectLater(
      call('podcast_refresh', {'podcastId': 2}),
      throwsA(_failure('not_found')),
    );
    expect(await changes(), isEmpty);
  });

  test('a lost reply after sending gives partial_write and an uncertain journal entry', () async {
    server.addPodcast(1, 'Garden Radio');
    final id = server.addEpisodes(1, 1).single;
    api.transformPushResult = (_) => throw OfflineException(_desktopToken);
    await expectLater(
      mark([id], 'played'),
      throwsA(
        _failure('partial_write').having(
          (error) => describeError(error).details,
          'details',
          {'changeId': isA<int>(), 'cause': 'network'},
        ),
      ),
    );
    expect(server.states[id]!.isPlayed, isTrue);
    final entry = (await changes()).single;
    expect(entry['state'], 'uncertain');
    await expectLater(
      undo(entry['changeId'] as int),
      throwsA(_failure('conflict')),
    );
  });

  test(
    'tokens stay out of responses, rejected feed errors and journal bytes',
    () async {
      server.addPodcast(1, 'Garden Radio $_desktopToken');
      final catalogue = await call('podcast_list');
      expect(jsonEncode(catalogue), isNot(contains(_desktopToken)));
      api.subscribeError = ApiException(
        422,
        'Invalid feed near $_desktopToken',
      );
      await expectLater(
        call('podcast_subscribe', {
          'feedUrl': 'https://feeds.example.test/1.xml',
        }),
        throwsA(
          _failure('invalid_input').having(
            (error) => describeError(error).message,
            'feed failure',
            'Invalid feed near [redacted]',
          ),
        ),
      );
      expect(await changes(), isEmpty);
      final changed = await call('podcast_update', {
        'podcastId': 1,
        'showInNewEpisodes': false,
      });
      expect(jsonEncode(changed), isNot(contains(_desktopToken)));
      expect(
        latin1.decode(journalFile.readAsBytesSync()),
        isNot(contains(_desktopToken)),
      );
      api.statusOverride = 401;
      await expectLater(
        call('podcast_list'),
        throwsA(_failure('authentication')),
      );
      api.statusOverride = null;
      api.online = false;
      await expectLater(call('podcast_list'), throwsA(_failure('network')));
    },
  );

  test('MCP lists match SqfliteLibrary and a Device picks up MCP marks and queue edits', () async {
    server.addPodcast(1, 'Garden Radio');
    server.addPodcast(2, 'Hidden Signals');
    server.setShowInNewEpisodes(2, false);
    final [fresh, started, newer, finished, gone] = server.addEpisodes(
      1,
      5,
      firstPublished: clock().subtract(const Duration(days: 8)),
    );
    final [hidden, otherStarted] = server.addEpisodes(
      2,
      2,
      firstPublished: clock(),
    );
    final list = server.listEpisodes(1)!;
    list.first = _episode(
      list.first,
      removed: true,
      publishedAt: list.first.publishedAt,
    );
    seedState(started, position: 22001, duration: 36101);
    seedState(
      otherStarted,
      position: 22001,
      duration: 21000,
      time: clock().add(const Duration(seconds: 1)),
    );
    seedState(finished, status: EpisodeStatus.dismissed);
    server.push(
      [],
      QueueState(episodeIds: [finished, newer, fresh], updatedAt: clock()),
    );
    final device = await Device.open(server);
    addTearDown(device.close);
    await device.loginAndStart('parity-device');

    final progress = await call('in_progress_list');
    expect(_ids(progress), [otherStarted, started]);
    expect(_ids(progress), device.library.inProgress.map((item) => item.id));
    expect(
      _rows(progress, 'episodes').first.containsKey('remainingSeconds'),
      isFalse,
    );
    expect(_rows(progress, 'episodes').last['remainingSeconds'], 14);
    final shown = await call('queue_get');
    expect(_ids(shown), device.library.queue.map((item) => item.id));
    final news = await call('new_episodes_list');
    expect(_ids(news), [newer, fresh]);
    expect(
      _ids(news),
      device.library
          .newEpisodes(since: newEpisodesCutoff(clock()))
          .map((item) => item.id),
    );
    expect(
      _rows(news, 'episodes').every((item) => item['inQueue'] == true),
      isTrue,
    );
    final removed =
        (await call('episode_get', {'episodeId': gone}))['episode'] as Json;
    expect(removed['removedFromFeed'], isTrue);

    await mark([fresh], 'played');
    await queue([hidden], expected: shown['updatedAt'] as String);
    await device.sync.syncNow();
    await device.sync.whenIdle();
    expect(device.library.stateOf(fresh).isPlayed, isTrue);
    expect(device.library.queue.map((item) => item.id), [hidden]);
  });
}

TypeMatcher<Object> _failure(String code) =>
    isA<Object>().having((error) => describeError(error).code, 'code', code);

List<Json> _rows(Json result, String key) => (result[key] as List).cast<Json>();
Iterable<int> _ids(Json result, [String key = 'episodes']) =>
    _rows(result, key).map((item) => item['id'] as int);

Episode _episode(
  Episode original, {
  String? title,
  DateTime? publishedAt,
  bool removed = false,
}) => Episode(
  id: original.id,
  podcastId: original.podcastId,
  title: title ?? original.title,
  enclosureUrl: original.enclosureUrl,
  publishedAt: publishedAt,
  durationS: 100,
  removedFromFeed: removed,
);

class _McpApi extends FakeApiClient {
  _McpApi(super.server);

  final aliases = <String, String>{};
  final feedChanges = <(int, String)>[];
  List<DirectoryPodcast> directory = [];
  String? directoryQuery;
  ApiException? directoryError;
  ApiException? subscribeError;
  ApiException? feedChangeError;
  bool? playedFilter;
  int? searchedPodcast;
  int? refreshedPodcast;
  var refreshStatusCalls = 0;
  var subscriptions = 0;
  var unsubscriptions = 0;
  var podcastUpdates = 0;
  RefreshStatus progress = (running: false, done: 0, total: 0);

  @override
  Future<Podcast> subscribe(String url, {Duration? timeout}) async {
    subscriptions++;
    if (subscribeError case final error?) throw error;
    final canonical = aliases[url] ?? url;
    final id = int.parse(
      Uri.parse(canonical).pathSegments.last.split('.').first,
    );
    if (server.listEpisodes(id) == null) server.addPodcast(id, 'The Orchard');
    return super.subscribe(canonical, timeout: timeout);
  }

  @override
  Future<Podcast> changeFeed(
    int podcastId,
    String url, {
    Duration? timeout,
  }) async {
    feedChanges.add((podcastId, url));
    if (feedChangeError case final error?) throw error;
    return super.changeFeed(podcastId, aliases[url] ?? url, timeout: timeout);
  }

  @override
  Future<void> unsubscribe(int podcastId, {Duration? timeout}) {
    unsubscriptions++;
    return super.unsubscribe(podcastId, timeout: timeout);
  }

  @override
  Future<void> setShowInNewEpisodes(
    int podcastId,
    bool show, {
    Duration? timeout,
  }) {
    podcastUpdates++;
    return super.setShowInNewEpisodes(podcastId, show, timeout: timeout);
  }

  @override
  Future<List<DirectoryPodcast>> searchDirectory(
    String query, {
    Duration? timeout,
  }) async {
    directoryQuery = query;
    if (directoryError case final error?) throw error;
    return directory;
  }

  @override
  Future<List<int>> searchPodcast(
    int podcastId,
    String query, {
    bool? played,
    Duration? timeout,
  }) async {
    searchedPodcast = podcastId;
    playedFilter = played;
    final list = server.listEpisodes(podcastId);
    if (list == null) throw ApiException(404, 'Podcast not found');
    return _search(
      list,
      query,
      played,
    ).take(200).map((episode) => episode.id).toList();
  }

  @override
  Future<List<int>> searchAll(
    String query, {
    bool? played,
    Duration? timeout,
  }) async {
    playedFilter = played;
    final podcasts = server.listPodcasts().where((p) => p.subscribed);
    final all = podcasts.expand((p) => server.listEpisodes(p.id)!);
    final words = podcastSearchWords(query);
    final matching =
        _search(all, query, played)
            .where((episode) => !podcastTitleMatches(episode.title, words))
            .toList()
          ..sort((a, b) {
            final byDate = (b.publishedAt ?? oldestTime).compareTo(
              a.publishedAt ?? oldestTime,
            );
            return byDate == 0 ? b.id.compareTo(a.id) : byDate;
          });
    return matching.take(100).map((episode) => episode.id).toList();
  }

  Iterable<Episode> _search(Iterable<Episode> all, String query, bool? played) {
    final words = podcastSearchWords(query);
    return all.where((episode) {
      final wasPlayed = server.states[episode.id]?.isPlayed ?? false;
      return (played == null || played == wasPlayed) &&
          podcastTitleMatches(
            '${episode.title} ${server.descriptions[episode.id] ?? ''}',
            words,
          );
    });
  }

  @override
  Future<RefreshStatus?> refresh({Duration? timeout}) async => progress;

  @override
  Future<RefreshStatus> refreshStatus() async {
    refreshStatusCalls++;
    return progress;
  }

  @override
  Future<void> refreshPodcast(int podcastId, {Duration? timeout}) async {
    await super.refreshPodcast(podcastId, timeout: timeout);
    refreshedPodcast = podcastId;
    server.addEpisodes(podcastId, 1);
  }

  @override
  Future<Fetched<List<Podcast>>?> podcasts({
    String? ifNoneMatch,
    Duration? timeout,
  }) async {
    final result = await super.podcasts(
      ifNoneMatch: ifNoneMatch,
      timeout: timeout,
    );
    if (result == null || refreshedPodcast == null) return result;
    return Fetched([
      for (final podcast in result.value)
        if (podcast.id == refreshedPodcast)
          podcast.copyWith(lastSuccessAt: server.clock())
        else
          podcast,
    ], result.etag);
  }
}

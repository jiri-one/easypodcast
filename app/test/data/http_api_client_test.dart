import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/data/http_api_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  late List<http.Request> requests;
  late Future<http.Response> Function(http.Request) handler;
  late HttpApiClient api;
  const serverId = '342896fe-729d-489a-86db-1e035275f3d1';

  setUp(() {
    requests = [];
    handler = (_) async => http.Response('{}', 200);
    api = HttpApiClient(
      serverUrl: 'https://podcasts.example.test/',
      token: 'abc',
      client: MockClient((request) {
        requests.add(request);
        return handler(request);
      }),
      timeout: const Duration(milliseconds: 200),
    );
  });

  http.Response json(
    Object body, {
    int status = 200,
    Map<String, String>? headers,
  }) => http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    status,
    headers: {'content-type': 'application/json; charset=utf-8', ...?headers},
  );

  const podcastJson = {
    'id': 3,
    'feed_url': 'https://feeds.example.test/3.xml',
    'title': 'Kaktusy a lidé',
    'author': 'Nobody',
    'description': 'Plain text',
    'image_url': null,
    'link': null,
    'subscribed': true,
    'episode_count': 12,
    'played_count': 4,
    'episodes_version': 'abc123',
    'last_success_at': '2026-11-26T14:03:07.120Z',
    'last_error': null,
  };

  test(
    'podcasts send the token and parse the server JSON with its ETag',
    () async {
      handler = (_) async => json([podcastJson], headers: {'etag': '"t1"'});
      final fetched = await api.podcasts();
      final request = requests.single;
      expect(request.method, 'GET');
      expect(
        request.url.toString(),
        'https://podcasts.example.test/api/podcasts',
      );
      expect(request.headers['Authorization'], 'Bearer abc');
      expect(request.headers.containsKey('If-None-Match'), isFalse);
      expect(fetched!.etag, '"t1"');
      final p = fetched.value.single;
      expect(p.title, 'Kaktusy a lidé');
      expect(p.showInNewEpisodes, isTrue);
      expect(p.playedCount, 4);
      expect(p.lastSuccessAt, DateTime.utc(2026, 11, 26, 14, 3, 7, 120));
    },
  );

  test(
    'the New episodes preference is parsed and sent as PUT or DELETE',
    () async {
      final hidden = {...podcastJson, 'show_in_new_episodes': false};
      expect(Podcast.fromJson(hidden).showInNewEpisodes, isFalse);

      handler = (_) async => http.Response('', 204);
      await api.setShowInNewEpisodes(3, false);
      await api.setShowInNewEpisodes(3, true);
      expect(requests.map((r) => '${r.method} ${r.url.path}'), [
        'DELETE /api/podcasts/3/new-episodes',
        'PUT /api/podcasts/3/new-episodes',
      ]);
    },
  );

  test('changing a feed sends the address and parses the podcast', () async {
    const url = 'https://feeds.example.test/moved.xml';
    const canonical = 'https://feeds.example.test/renamed.xml';
    handler = (_) async => json({...podcastJson, 'feed_url': canonical});

    final podcast = await api.changeFeed(3, url);
    final request = requests.single;
    expect(request.method, 'PUT');
    expect(request.url.path, '/api/podcasts/3/feed');
    expect(jsonDecode(request.body), {'feed_url': url});
    expect(podcast.id, 3);
    expect(podcast.feedUrl, canonical);
  });

  test('watch picks use authenticated PUT and DELETE without a body', () async {
    handler = (_) async => http.Response('', 204);
    await api.setPickedForWatch(81, true);
    await api.setPickedForWatch(92, false);
    expect(requests.map((r) => '${r.method} ${r.url.path}'), [
      'PUT /api/episodes/81/watch',
      'DELETE /api/episodes/92/watch',
    ]);
    for (final request in requests) {
      expect(request.bodyBytes, isEmpty);
      expect(request.headers['Authorization'], 'Bearer abc');
    }
  });

  test('state distinguishes a watch from a missing or null report', () async {
    final state = <String, Object?>{
      'episodes': [],
      'queue': null,
      'server_time': '2026-11-26T14:05:00.000Z',
      'server_id': serverId,
    };
    handler = (_) async => json(state);
    expect((await api.fetchState())!.value.watch, isNull);
    state['watch'] = null;
    expect((await api.fetchState())!.value.watch, isNull);
    state['watch'] = {
      'picked': [17, 8],
      'downloaded': [3, 17],
    };
    final watch = (await api.fetchState())!.value.watch!;
    expect(watch.picked, [17, 8]);
    expect(watch.downloaded, [3, 17]);
  });

  test('304 returns null and If-None-Match is sent', () async {
    handler = (_) async => http.Response('', 304);
    expect(await api.podcasts(ifNoneMatch: '"t1"'), isNull);
    expect(await api.episodes(3, ifNoneMatch: '"e1"'), isNull);
    expect(await api.fetchState(ifNoneMatch: 'W/"s1"'), isNull);
    expect(requests[0].headers['If-None-Match'], '"t1"');
    expect(requests[1].url.path, '/api/podcasts/3/episodes');
    expect(requests[1].headers['If-None-Match'], '"e1"');
    expect(requests[2].url.path, '/api/state');
    expect(requests[2].headers['If-None-Match'], 'W/"s1"');
    expect(requests[2].headers['Prefer'], isNull);
  });

  test(
    'a waiting state request sends Prefer and needs the reply to apply it',
    () async {
      handler = (_) async => http.Response(
        '',
        304,
        headers: {'etag': 'W/"s1"', 'preference-applied': 'wait=50'},
      );
      expect(
        await api.fetchState(
          ifNoneMatch: 'W/"s1"',
          wait: const Duration(seconds: 50),
        ),
        isNull,
      );
      expect(requests.single.headers['If-None-Match'], 'W/"s1"');
      expect(requests.single.headers['Prefer'], 'wait=50');

      handler = (_) async =>
          http.Response('', 304, headers: {'etag': 'W/"s1"'});
      await expectLater(
        api.fetchState(
          ifNoneMatch: 'W/"s1"',
          wait: const Duration(seconds: 50),
        ),
        throwsA(isA<StateWaitUnsupported>()),
      );

      for (final etag in [null, '']) {
        handler = (_) async => json(
          {
            'episodes': <Object>[],
            'queue': null,
            'server_time': '2026-11-26T14:05:00.000Z',
            'server_id': serverId,
          },
          headers: {'preference-applied': 'wait=50', 'etag': ?etag},
        );
        await expectLater(
          api.fetchState(
            ifNoneMatch: 'W/"s1"',
            wait: const Duration(seconds: 50),
          ),
          throwsA(isA<StateWaitUnsupported>()),
        );
      }
    },
  );

  test('episode detail carries the description', () async {
    handler = (_) async => json({
      'id': 7,
      'podcast_id': 3,
      'guid': 'g7',
      'title': 'Seven',
      'published_at': null,
      'duration_s': 1800,
      'enclosure_url': 'https://media.example.test/7.mp3',
      'enclosure_type': 'audio/mpeg',
      'enclosure_length': null,
      'link': null,
      'image_url': null,
      'removed_from_feed': false,
      'description': 'Links stay as https://example.test',
    });
    final detail = await api.episode(7);
    expect(detail.episode.durationS, 1800);
    expect(detail.description, 'Links stay as https://example.test');
  });

  test('an episode thumbnail waits past the usual timeout', () async {
    handler = (_) async {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      return http.Response.bytes([0xff, 0xd8, 0xff], 200);
    };
    const image = 'https://img.example.test/7 a.png?size=big&v=2';
    expect(await api.episodeThumbnail(7, image), [0xff, 0xd8, 0xff]);
    final request = requests.single;
    expect(request.method, 'GET');
    expect(request.url.path, '/api/episodes/7/thumbnail');
    expect(request.url.queryParameters, {'image': image});
    expect(request.headers['Authorization'], 'Bearer abc');
  });

  test(
    'each import releases its abort listener before the move ends',
    () async {
      final transfer = Completer<void>();
      final released = Completer<void>();
      final waiting = Completer<void>();
      final api = HttpApiClient(
        serverUrl: 'https://podcasts.example.test',
        token: 'abc',
        client: MockClient.streaming((request, body) async {
          await body.drain<void>();
          final trigger = (request as http.Abortable).abortTrigger!;
          if (!released.isCompleted) {
            trigger.then((_) => released.complete());
            return http.StreamedResponse(
              Stream.value(utf8.encode('{"episode_ids":[1]}')),
              200,
            );
          }
          waiting.complete();
          await trigger;
          throw http.RequestAbortedException(request.url);
        }),
      )..transferAbort = transfer;
      expect(await api.importPodcast(utf8.encode('{}')), [1]);
      await released.future.timeout(const Duration(seconds: 1));
      expect(transfer.isCompleted, isFalse);
      final pending = expectLater(
        api.importPodcast(utf8.encode('{}')),
        throwsA(isA<OfflineException>()),
      );
      await waiting.future;
      transfer.complete();
      await pending.timeout(const Duration(seconds: 1));
    },
  );

  test('a thumbnail request the app stops waiting for is aborted', () async {
    final aborted = Completer<void>();
    final api = HttpApiClient(
      serverUrl: 'https://podcasts.example.test',
      token: 'abc',
      client: MockClient.streaming((request, _) {
        (request as http.Abortable).abortTrigger!.then(
          (_) => aborted.complete(),
        );
        return Completer<http.StreamedResponse>().future;
      }),
    );
    await expectLater(
      api.episodeThumbnail(
        7,
        'https://img.example.test/7.png',
        timeout: const Duration(milliseconds: 10),
      ),
      throwsA(isA<OfflineException>()),
    );
    await aborted.future.timeout(const Duration(seconds: 1));
  });

  test('search encodes the query and optional played filter', () async {
    handler = (_) async => json({
      'episode_ids': [7, 2, 8],
    });
    const query = 'Tomáš & Roud + další # díl';
    for (final played in [null, true, false]) {
      requests.clear();
      expect(await api.searchPodcast(3, query, played: played), [7, 2, 8]);
      expect(await api.searchAll(query, played: played), [7, 2, 8]);
      expect(requests.map((r) => r.url.path), [
        '/api/podcasts/3/search',
        '/api/search',
      ]);
      for (final request in requests) {
        expect(request.method, 'GET');
        expect(request.url.queryParameters, {
          'q': query,
          if (played != null) 'played': '$played',
        });
        expect(request.url.hasFragment, isFalse);
        expect(request.headers['Authorization'], 'Bearer abc');
      }
    }
  });

  test(
    'preview encodes the full feed address and reads episode details',
    () async {
      const url = 'https://railway.example/feed?q=vlak+č.1&line=2%203#stop';
      handler = (_) async => json({
        'description': 'Výlet',
        'link': 'https://railway.example',
        'episode_count': 11,
        'episodes': [
          {
            'title': 'Most',
            'published_at': '2026-12-24T11:00:00.123Z',
            'duration_s': 2700,
          },
          {'title': 'Brno', 'published_at': null, 'duration_s': null},
        ],
      });
      final preview = await api.previewPodcast(url);
      final request = requests.single;
      expect(request.method, 'GET');
      expect(request.url.path, '/api/podcasts/preview');
      expect(request.url.queryParameters, {'feed_url': url});
      expect(request.url.hasFragment, isFalse);
      expect(request.headers['Authorization'], 'Bearer abc');
      expect(preview.description, 'Výlet');
      expect(preview.link, 'https://railway.example');
      expect(preview.episodeCount, 11);
      expect(preview.episodes, [
        (
          title: 'Most',
          publishedAt: DateTime.utc(2026, 12, 24, 11, 0, 0, 123),
          durationS: 2700,
        ),
        (title: 'Brno', publishedAt: null, durationS: null),
      ]);
    },
  );

  test('directory search encodes the query and parses the results', () async {
    handler = (_) async => json([
      {
        'feed_url': 'https://railway.example/feed.xml',
        'title': 'Noční vlak',
        'author': 'Jana Hlaváčková',
        'image_url': 'https://images.example/railway.jpg',
        'subscribed': true,
      },
      {
        'feed_url': 'https://planes.example/feed.xml',
        'title': 'Papírová letadla',
        'image_url': null,
        'subscribed': false,
      },
    ]);
    const query = 'Noční vlak & spol.';
    expect(await api.searchDirectory(query), [
      (
        feedUrl: 'https://railway.example/feed.xml',
        title: 'Noční vlak',
        author: 'Jana Hlaváčková',
        imageUrl: 'https://images.example/railway.jpg',
        subscribed: true,
      ),
      (
        feedUrl: 'https://planes.example/feed.xml',
        title: 'Papírová letadla',
        author: '',
        imageUrl: null,
        subscribed: false,
      ),
    ]);
    final request = requests.single;
    expect(request.method, 'GET');
    expect(request.url.path, '/api/directory');
    expect(request.url.queryParameters, {'q': query});
    expect(request.headers['Authorization'], 'Bearer abc');
  });

  test(
    'state parses measured duration, a missing queue and server time',
    () async {
      handler = (_) async => json(
        {
          'episodes': [
            {
              'episode_id': 7,
              'position_ms': 61000,
              'status': '',
              'duration_ms': 165000,
              'updated_at': '2026-11-26T14:03:07.120Z',
            },
          ],
          'queue': null,
          'server_time': '2026-11-26T14:05:00.000Z',
          'server_id': serverId,
        },
        headers: {'etag': 'W/"s1"'},
      );
      final fetched = (await api.fetchState())!;
      final snapshot = fetched.value;
      expect(fetched.etag, 'W/"s1"');
      expect(snapshot.serverId, serverId);
      expect(snapshot.queue, isNull);
      expect(snapshot.episodes.single.isInProgress, isTrue);
      expect(snapshot.episodes.single.durationMs, 165000);
      expect(snapshot.serverTime, DateTime.utc(2026, 11, 26, 14, 5));
    },
  );

  test(
    'pushState sends states and queue in one body and parses unknown ids',
    () async {
      handler = (_) async => json({
        'episodes': [
          {
            'episode_id': 7,
            'position_ms': 0,
            'status': 'played',
            'duration_ms': null,
            'updated_at': '2026-11-26T14:03:07.120Z',
          },
        ],
        'queue': {
          'episode_ids': [8],
          'updated_at': '2026-11-26T14:03:07.121Z',
        },
        'unknown': [9],
        'server_id': serverId,
      });
      final at = DateTime.utc(2026, 11, 26, 14, 3, 7, 120);
      final result = await api.pushState(
        serverId: serverId,
        episodes: [
          EpisodeState(
            episodeId: 7,
            positionMs: 0,
            status: EpisodeStatus.played,
            durationMs: 165000,
            updatedAt: at,
          ),
        ],
        queue: QueueState(episodeIds: [8, 9], updatedAt: at),
      );
      final request = requests.single;
      expect(request.method, 'POST');
      expect(request.url.path, '/api/state');
      expect(request.headers['Content-Type'], startsWith('application/json'));
      expect(jsonDecode(request.body), {
        'server_id': serverId,
        'episodes': [
          {
            'episode_id': 7,
            'position_ms': 0,
            'status': 'played',
            'duration_ms': 165000,
            'updated_at': '2026-11-26T14:03:07.120Z',
          },
        ],
        'queue': {
          'episode_ids': [8, 9],
          'updated_at': '2026-11-26T14:03:07.120Z',
        },
      });
      expect(result.serverId, serverId);
      expect(result.unknown, [9]);
      expect(result.queue!.episodeIds, [8]);
      expect(result.episodes.single.isPlayed, isTrue);
      expect(result.episodes.single.durationMs, isNull);

      await api.pushState();
      expect(jsonDecode(requests.last.body), {'episodes': <Object>[]});
    },
  );

  test('episodeState returns null for no state', () async {
    handler = (_) async => json({'state': null});
    expect(await api.episodeState(7), isNull);
    expect(requests.single.url.path, '/api/episodes/7/state');
  });

  test(
    'reads manual refresh status and accepts an empty legacy response',
    () async {
      handler = (_) async => http.Response('', 202);
      expect(await api.refresh(), isNull);
      handler = (request) async => json({
        'running': true,
        'done': 1,
        'total': 3,
      }, status: request.method == 'POST' ? 202 : 200);
      const progress = (running: true, done: 1, total: 3);
      expect(await api.refresh(), progress);
      expect(await api.refreshStatus(), progress);
      expect(requests.last.method, 'GET');
      expect(requests.last.url.path, '/api/refresh');
      handler = (_) async => json({'running': true});
      await expectLater(api.refreshStatus(), throwsFormatException);
    },
  );

  test(
    'refreshPodcast posts with the token and accepts an empty reply',
    () async {
      handler = (_) async => http.Response('', 204);
      await api.refreshPodcast(3);
      final request = requests.single;
      expect(request.method, 'POST');
      expect(request.url.path, '/api/podcasts/3/refresh');
      expect(request.headers['Authorization'], 'Bearer abc');
      expect(request.body, isEmpty);

      handler = (_) async =>
          json({'error': 'feed refresh timed out'}, status: 504);
      await expectLater(api.refreshPodcast(3), throwsA(isA<ApiException>()));
    },
  );

  test('errors carry the server message', () async {
    handler = (_) async => json({'error': 'not a usable feed'}, status: 422);
    await expectLater(
      api.subscribe('https://feeds.example.test/broken.xml'),
      throwsA(
        isA<ApiException>()
            .having((e) => e.statusCode, 'status', 422)
            .having((e) => e.message, 'message', 'not a usable feed'),
      ),
    );
    handler = (_) async => http.Response(
      '<html>Bad gateway</html>',
      502,
      reasonPhrase: 'Bad Gateway',
    );
    await expectLater(
      api.refresh(),
      throwsA(
        isA<ApiException>().having((e) => e.message, 'message', 'Bad Gateway'),
      ),
    );
  });

  test('401 forgets the token and reports the logged-out session', () async {
    var called = 0;
    api.onUnauthorized = () => called++;
    handler = (_) async =>
        json({'error': 'valid bearer token required'}, status: 401);
    await expectLater(api.fetchState(), throwsA(isA<ApiException>()));
    expect(called, 1);
    expect(api.token, isNull);
  });

  test(
    'a delayed 401 from the previous token leaves the new session active',
    () async {
      final reply = Completer<http.Response>();
      handler = (_) => reply.future;
      var unauthorized = false;
      api.onUnauthorized = () => unauthorized = true;

      final rejected = expectLater(
        api.fetchState(),
        throwsA(isA<ApiException>()),
      );
      api.token = 'new-token';
      reply.complete(json({'error': 'token revoked'}, status: 401));
      await rejected;
      expect(api.token, 'new-token');
      expect(unauthorized, isFalse);
    },
  );

  test('wrong credentials at login are not a lost session', () async {
    var called = 0;
    api.onUnauthorized = () => called++;
    handler = (_) async => json({'error': 'wrong credentials'}, status: 401);
    await expectLater(
      api.login(
        serverUrl: 'https://other.example.test',
        username: 'listener',
        password: 'nope',
        deviceName: 'phone',
      ),
      throwsA(isA<ApiException>().having((e) => e.statusCode, 'status', 401)),
    );
    expect(called, 0);
    expect(api.token, 'abc');
    expect(api.serverUrl, 'https://podcasts.example.test');
  });

  test('login switches server and token', () async {
    handler = (_) async =>
        json({'token': 'new-token', 'device_id': 4, 'server_id': serverId});
    final result = await api.login(
      serverUrl: 'https://other.example.test/api/',
      username: 'listener',
      password: 'secret',
      deviceName: 'phone',
    );
    final request = requests.single;
    expect(request.url.toString(), 'https://other.example.test/api/login');
    expect(request.headers.containsKey('Authorization'), isFalse);
    expect(jsonDecode(request.body), {
      'username': 'listener',
      'password': 'secret',
      'device_name': 'phone',
    });
    expect(result.deviceId, 4);
    expect(result.serverId, serverId);
    expect(api.token, 'new-token');
    expect(api.serverUrl, 'https://other.example.test');
  });

  test('adding a device keeps the original sign-in', () async {
    handler = (_) async => json({
      'token': 'other',
      'device_id': 9,
      'server_id': serverId,
    }, status: 201);
    final result = await api.addDevice('Hodinky Žofie');
    final request = requests.single;
    expect(request.method, 'POST');
    expect(request.url.path, '/api/devices');
    expect(request.headers['Authorization'], 'Bearer abc');
    expect(jsonDecode(request.body), {'device_name': 'Hodinky Žofie'});
    expect(result.token, 'other');
    expect(result.deviceId, 9);
    expect(result.serverId, serverId);
    expect(api.token, 'abc');
  });

  test('revoking another device leaves this one signed in', () async {
    var unauthorized = false;
    api.onUnauthorized = () => unauthorized = true;
    handler = (_) async => json({'error': 'already revoked'}, status: 401);
    await expectLater(
      api.revoke('other'),
      throwsA(isA<ApiException>().having((e) => e.statusCode, 'status', 401)),
    );
    final request = requests.single;
    expect(request.method, 'POST');
    expect(request.url.path, '/api/logout');
    expect(request.headers['Authorization'], 'Bearer other');
    expect(api.token, 'abc');
    expect(unauthorized, isFalse);
  });

  test(
    'logout forgets the token even when the server is unreachable',
    () async {
      handler = (_) async => throw const SocketException('unreachable');
      await expectLater(api.logout(), throwsA(isA<OfflineException>()));
      expect(api.token, isNull);
    },
  );

  test('network failures and timeouts become OfflineException', () async {
    handler = (_) async => throw http.ClientException('connection refused');
    await expectLater(api.fetchState(), throwsA(isA<OfflineException>()));

    handler = (_) async => throw const SocketException('no route');
    await expectLater(api.fetchState(), throwsA(isA<OfflineException>()));

    handler = (_) => Completer<http.Response>().future;
    await expectLater(api.fetchState(), throwsA(isA<OfflineException>()));

    final watch = Stopwatch()..start();
    await expectLater(
      api.episodeState(7, timeout: const Duration(milliseconds: 20)),
      throwsA(isA<OfflineException>()),
    );
    expect(watch.elapsed, lessThan(const Duration(milliseconds: 150)));
  });

  testWidgets('feed operations and large reads get their full time budget', (
    tester,
  ) async {
    final api = HttpApiClient(
      serverUrl: 'https://podcasts.example.test',
      token: 'abc',
      client: MockClient((_) => Completer<http.Response>().future),
    );
    final expired = <String>[];
    Future<void> watch(String name, Future<Object?> request) async {
      try {
        await request;
      } on OfflineException {
        expired.add(name);
      }
    }

    final done = Future.wait([
      watch('subscribe', api.subscribe('https://feeds.example.test/3.xml')),
      watch('preview', api.previewPodcast('https://feeds.example.test/3.xml')),
      watch(
        'change feed',
        api.changeFeed(3, 'https://feeds.example.test/4.xml'),
      ),
      watch('import', api.importOpml('<opml/>')),
      watch('refresh', api.refreshPodcast(3)),
      watch('episodes', api.episodes(3)),
      watch('state', api.fetchState()),
      watch('wait', api.fetchState(wait: const Duration(seconds: 50))),
    ]);
    await tester.pump(const Duration(seconds: 29));
    expect(expired, isEmpty);
    await tester.pump(const Duration(seconds: 1));
    expect(expired, unorderedEquals(['episodes', 'state']));
    await tester.pump(const Duration(seconds: 34));
    expect(expired, hasLength(2));
    await tester.pump(const Duration(seconds: 1));
    expect(expired, unorderedEquals(['episodes', 'state', 'wait']));
    await tester.pump(const Duration(seconds: 24));
    expect(expired, hasLength(3));
    await tester.pump(const Duration(seconds: 1));
    expect(
      expired,
      unorderedEquals([
        'episodes',
        'state',
        'wait',
        'subscribe',
        'preview',
        'change feed',
        'import',
        'refresh',
      ]),
    );
    await done;
  });

  test('OPML import sends the document and parses failures', () async {
    handler = (_) async => json({
      'added': 2,
      'existing': 1,
      'failed': [
        {
          'feed_url': 'https://feeds.example.test/gone.xml',
          'error': 'HTTP 404',
        },
      ],
    });
    final result = await api.importOpml('<opml version="2.0"><body/></opml>');
    expect(requests.single.body, '<opml version="2.0"><body/></opml>');
    expect(result.added, 2);
    expect(result.failed.single.error, 'HTTP 404');
  });
}

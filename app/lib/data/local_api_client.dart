import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' show Locale, PlatformDispatcher;

import 'package:connectivity_plus/connectivity_plus.dart';

import '../core/api.dart';
import '../core/models.dart';
import '../core/settings.dart';
import 'feed_library.dart';
import 'local_catalogue.dart';
import 'local_store.dart';

enum _Attempt { skipped, reached, offline }

class LocalApiClient implements ApiClient {
  LocalApiClient(
    LocalStore store, {
    this._settings,
    this._network,
    this._clock = nowUtc,
    double Function()? jitter,
    this._locale,
    this._appleUrl = 'https://itunes.apple.com/search',
    this._youradioUrl = 'https://api.youradio.cz/news/v2.0/shows',
  }) : _catalogue = LocalCatalogue(store.db, store.meta(MetaKey.serverId)!),
       _jitter = jitter ?? Random().nextDouble;

  final LocalCatalogue _catalogue;
  final Settings? _settings;
  final Future<List<ConnectivityResult>> Function()? _network;
  final DateTime Function() _clock;
  final double Function() _jitter;
  final Locale? _locale;
  final String _appleUrl;
  final String _youradioUrl;
  static const _feeds = FeedLibrary();
  final _running = <int, Future<_Attempt>>{};
  static const _idle = (running: false, done: 0, total: 0);
  RefreshStatus _manual = _idle;
  Object? _manualError;
  bool _closed = false;
  int _calls = 0;

  Future<T> _call<T>(Future<T> Function() invoke, {int status = 422}) async {
    if (_closed) throw OfflineException();
    _calls++;
    try {
      // AOT code would read a stale count in a finally after a throw in the catch.
      return await invoke().whenComplete(() => _calls--);
    } on FeedLibraryException catch (error) {
      if (error.kind == FeedErrorKind.connection) throw OfflineException(error);
      throw ApiException(status, error.message);
    }
  }

  /// Completes when interrupted refreshes are due again.
  Future<void> close() async {
    _closed = true;
    while (_calls > 0 || _running.isNotEmpty) {
      // A worker isolate may still be starting when the first cancel arrives.
      _feeds.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  @override
  Future<Fetched<List<Podcast>>?> podcasts({
    String? ifNoneMatch,
    Duration? timeout,
  }) async {
    final list = await _catalogue.podcasts();
    var hash = 0xcbf29ce484222325;
    for (final p in list) {
      final fields = jsonEncode([
        p.id,
        p.feedUrl,
        p.title,
        p.author,
        p.description,
        p.imageUrl,
        p.link,
        p.subscribed,
        p.showInNewEpisodes,
        p.episodeCount,
        p.playedCount,
        p.episodesVersion,
        p.lastSuccessAt?.millisecondsSinceEpoch,
        p.lastError,
      ]);
      for (final unit in fields.codeUnits) {
        hash = (hash ^ unit) * 0x100000001b3;
      }
    }
    final etag = '"${hash.toRadixString(16)}"';
    return etag == ifNoneMatch ? null : Fetched(list, etag);
  }

  @override
  Future<Fetched<List<Episode>>?> episodes(
    int podcastId, {
    String? ifNoneMatch,
    Duration? timeout,
  }) => _catalogue.episodes(podcastId, ifNoneMatch);

  @override
  Future<({Episode episode, String description})> episode(
    int episodeId, {
    Duration? timeout,
  }) => _catalogue.episode(episodeId);

  @override
  Future<Podcast> subscribe(String feedUrl, {Duration? timeout}) async =>
      (await _subscribe(feedUrl)).podcast;

  Future<({Podcast podcast, bool added})> _subscribe(String feedUrl) async {
    final address = await _call(() => _feeds.normalizeUrl(feedUrl));
    final known = await _catalogue.resubscribe(address, _clock());
    if (known != null) return (podcast: known, added: false);
    final response = await _call(() => _feeds.fetch(address));
    return _save(null, address, response);
  }

  Future<({Podcast podcast, bool added})> _save(
    int? id,
    String address,
    FeedResponse response,
  ) async {
    final incoming = response.document?.episodes;
    final existing = id == null || incoming == null
        ? const <Map<String, Object?>>[]
        : await _catalogue.identities(id);
    FeedMatches? matches;
    if (incoming != null) {
      final ambiguous = id == null
          ? const <String>[]
          : await _catalogue.ambiguous(id);
      final addresses = _newAddresses(existing, incoming);
      matches = await _call(
        () => _feeds.match(
          existing: [
            for (final row in existing)
              (
                id: row['id'] as int,
                guid: row['guid'] as String,
                enclosureUrl:
                    addresses[row['id']] ?? row['enclosure_url'] as String,
              ),
          ],
          ambiguous: ambiguous,
          incoming: [
            for (final e in incoming)
              (
                guid: e.guid,
                enclosureUrl: e.enclosureUrl,
                publishedAt: e.publishedAt,
              ),
          ],
        ),
      );
    }
    final now = _clock();
    return _catalogue.save(
      podcastId: id,
      original: address,
      response: response,
      matches: matches,
      existing: existing,
      now: now,
      next: now.add(_delay(0)),
    );
  }

  // A copy without GUIDs has only this for feeds that change addresses on every download.
  static Map<Object?, String> _newAddresses(
    List<CatalogueRow> existing,
    List<FeedEpisode> incoming,
  ) {
    final copied = existing.where(
      (row) =>
          row['guid'] == '' &&
          row['fingerprint'] == '' &&
          row['published_at'] != null,
    );
    if (copied.isEmpty) return const {};
    final before = {for (final row in existing) row['enclosure_url']};
    final now = {for (final e in incoming) e.enclosureUrl};
    final added = {
      for (final e in incoming)
        if (!before.contains(e.enclosureUrl))
          (e.title, e.publishedAt?.millisecondsSinceEpoch): e.enclosureUrl,
    };
    return {
      for (final row in copied)
        if (!now.contains(row['enclosure_url']))
          row['id']: ?added.remove((row['title'], row['published_at'])),
    };
  }

  @override
  Future<void> unsubscribe(int podcastId, {Duration? timeout}) =>
      _catalogue.updatePodcast(podcastId, {'subscribed': 0});

  @override
  Future<void> setShowInNewEpisodes(
    int podcastId,
    bool show, {
    Duration? timeout,
  }) => _catalogue.updatePodcast(podcastId, {
    'show_in_new_episodes': show ? 1 : 0,
  });

  @override
  Future<List<int>> searchPodcast(
    int podcastId,
    String query, {
    bool? played,
    Duration? timeout,
  }) => _search(podcastId, query, played);

  @override
  Future<List<int>> searchAll(
    String query, {
    bool? played,
    Duration? timeout,
  }) => _search(null, query, played);

  static final _space = RegExp(r'\p{White_Space}+', unicode: true);
  static final _appleCountry = RegExp(r'^[A-Z]{2}$');

  Future<List<int>> _search(int? id, String query, bool? played) async {
    final normalized = (await _call(() => _feeds.normalizeTexts([query])))
        .single;
    final words = normalized.split(_space).where((w) => w.isNotEmpty).toList();
    if (words.join(' ').runes.length < 2 || query.contains('\x00')) {
      throw ApiException(400, 'invalid query');
    }
    return _catalogue.search(id, words.toSet().toList(), played);
  }

  @override
  Future<List<DirectoryPodcast>> searchDirectory(
    String query, {
    Duration? timeout,
  }) async {
    if (query.trim().runes.length < 2) throw ApiException(400, 'invalid query');
    final locale = _locale ?? PlatformDispatcher.instance.locale;
    final country = locale.countryCode;
    final results = await _call(
      () => _feeds.searchDirectory(
        query,
        appleUrl: Uri.parse(_appleUrl)
            .replace(
              queryParameters: {
                // Apple answers 400 to numeric regions such as 419.
                if (country != null && _appleCountry.hasMatch(country))
                  'country': country,
              },
            )
            .toString(),
        youradioUrl: locale.languageCode == 'cs' || country == 'CZ'
            ? _youradioUrl
            : null,
      ),
      status: 502,
    );
    final subscribed = await _catalogue.subscribedAliases();
    return [
      for (final p in results)
        (
          feedUrl: p.feedUrl,
          title: p.title,
          author: p.author,
          imageUrl: p.imageUrl,
          subscribed: subscribed.contains(p.feedUrl),
        ),
    ];
  }

  @override
  Future<Uint8List> episodeThumbnail(
    int episodeId,
    String imageUrl, {
    Duration? timeout,
  }) async {
    await _catalogue.checkImage(episodeId, imageUrl);
    if (_network != null &&
        (_settings?.downloadOnWifiOnly ?? true) &&
        !(await _network()).contains(ConnectivityResult.wifi)) {
      throw OfflineException();
    }
    return _call(() => _feeds.thumbnail(imageUrl), status: 502);
  }

  @override
  Future<String> exportOpml({Duration? timeout}) async {
    final podcasts = await _catalogue.podcasts();
    return _call(
      () => _feeds.exportOpml([
        for (final p in podcasts)
          if (p.subscribed) (title: p.title, feedUrl: p.feedUrl, link: p.link),
      ]),
    );
  }

  @override
  Future<OpmlImportResult> importOpml(String opml, {Duration? timeout}) async {
    final urls = await _call(() => _feeds.parseOpml(opml), status: 400);
    final errors = List<String?>.filled(urls.length, null);
    var added = 0;
    var existing = 0;
    await _workers(urls.length, 4, (i) async {
      try {
        if ((await _subscribe(urls[i])).added) {
          added++;
        } else {
          existing++;
        }
      } on ApiException catch (e) {
        if (e.statusCode != 422) rethrow;
        errors[i] = e.message;
      } on OfflineException catch (e) {
        errors[i] = e.cause?.toString() ?? 'feed request failed';
      }
    });
    return OpmlImportResult(
      added: added,
      existing: existing,
      failed: [
        for (final (i, error) in errors.indexed)
          if (error != null) (feedUrl: urls[i], error: error),
      ],
    );
  }

  Future<void> _workers(
    int count,
    int limit,
    Future<void> Function(int) work,
  ) async {
    var next = 0;
    Future<void> worker() async {
      while (!_closed && next < count) {
        await work(next++);
      }
    }

    await Future.wait([for (var i = 0; i < min(count, limit); i++) worker()]);
  }

  Duration _delay(int failures) {
    if (failures >= 5) return const Duration(hours: 24);
    final interval = Duration(hours: 1 << failures);
    return interval * (0.9 + _jitter() * (failures == 0 ? 0.2 : 0.1));
  }

  Future<bool> _online() async =>
      _network == null ||
      (await _network()).any((r) => r != ConnectivityResult.none);

  Future<bool> refreshDue() async {
    if (_closed || !await _online()) return false;
    final ids = await _catalogue.targets(_clock());
    var changed = false;
    await _workers(ids.length, 3, (i) async {
      final attempt = await _refresh(ids[i], dueOnly: true);
      if (attempt != _Attempt.skipped) changed = true;
    });
    return changed;
  }

  @override
  Future<RefreshStatus> refresh({Duration? timeout}) async {
    if (!await _online() || _closed) throw OfflineException();
    if (!_manual.running) {
      _manual = (running: true, done: 0, total: 0);
      _manualError = null;
      unawaited(_refreshAll());
    }
    return _manual;
  }

  Future<void> _refreshAll() async {
    try {
      final ids = await _catalogue.targets(null);
      _manual = (running: true, done: 0, total: ids.length);
      var reached = false;
      var offline = false;
      await _workers(ids.length, 3, (i) async {
        final attempt = await _refresh(ids[i]);
        reached |= attempt == _Attempt.reached;
        offline |= attempt == _Attempt.offline;
        _manual = (running: true, done: _manual.done + 1, total: ids.length);
      });
      if (!reached && offline) _manualError = OfflineException();
    } on Object catch (error) {
      _manualError = error;
    } finally {
      _manual = _idle;
    }
  }

  @override
  Future<RefreshStatus> refreshStatus() async {
    if (_manualError case final error?) {
      _manualError = null;
      throw error;
    }
    return _manual;
  }

  @override
  Future<void> refreshPodcast(int podcastId, {Duration? timeout}) async {
    final attempt = await _refresh(podcastId);
    if (attempt == _Attempt.skipped) {
      throw ApiException(404, 'podcast not found');
    }
    if (attempt == _Attempt.offline) throw OfflineException();
  }

  Future<_Attempt> _refresh(int id, {bool dueOnly = false}) {
    if (_closed) return Future.value(_Attempt.offline);
    return _running[id] ??= _attempt(id, dueOnly).whenComplete(() {
      _running.remove(id);
    });
  }

  Future<_Attempt> _attempt(int id, bool dueOnly) async {
    final target = await _catalogue.claim(
      id,
      _clock(),
      _delay,
      dueOnly: dueOnly,
    );
    if (target == null) return _Attempt.skipped;
    try {
      final response = await _call(
        () => _feeds.fetch(
          target.url,
          etag: target.etag,
          lastModified: target.lastModified,
        ),
      );
      await _save(id, target.url, response);
      return _Attempt.reached;
    } on Exception catch (error) {
      if (error is ApiException && error.statusCode == 409) rethrow;
      final offline = error is OfflineException;
      final message = switch (error) {
        OfflineException(:final cause) =>
          cause?.toString() ?? 'feed request failed',
        ApiException(:final message) ||
        FeedLibraryException(:final message) => message,
        _ => 'could not refresh feed',
      };
      final interrupted = offline && _closed;
      final delay = interrupted
          ? Duration.zero
          : offline
          ? const Duration(minutes: 1)
          : target.backoff;
      await _catalogue.updatePodcast(id, {
        if (!interrupted) 'last_error': message,
        if (offline) 'failures': target.failures,
        'next_refresh_at': _clock().add(delay).millisecondsSinceEpoch,
      });
      return offline ? _Attempt.offline : _Attempt.reached;
    }
  }

  @override
  Future<Fetched<StateSnapshot>?> fetchState({
    String? ifNoneMatch,
    Duration? timeout,
    Duration? wait,
    Completer<void>? abort,
  }) async {
    if (wait != null) throw const StateWaitUnsupported();
    return null;
  }

  @override
  Future<EpisodeState?> episodeState(
    int episodeId, {
    Duration? timeout,
  }) async => null;

  @override
  Future<StatePushResult> pushState({
    String? serverId,
    List<EpisodeState> episodes = const [],
    QueueState? queue,
    Duration? timeout,
  }) async => StatePushResult(
    episodes: episodes,
    queue: queue,
    unknown: const [],
    serverId: _catalogue.libraryId,
  );

  @override
  Future<Podcast> changeFeed(
    int podcastId,
    String feedUrl, {
    Duration? timeout,
  }) async => throw UnsupportedError('changeFeed');

  @override
  Future<LoginResult> login({
    required String serverUrl,
    required String username,
    required String password,
    required String deviceName,
    Duration? timeout,
  }) async => throw UnsupportedError('login');

  @override
  Future<void> logout({Duration? timeout}) async =>
      throw UnsupportedError('logout');
}

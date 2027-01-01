import 'dart:async';
import 'dart:typed_data';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/ui/podcast_search.dart';

import 'demo_library.dart';

class DemoApiClient implements ApiClient {
  DemoApiClient(this._library);

  final DemoLibrary _library;
  final thumbnailRequests = <int>[];

  @override
  Future<Fetched<List<Podcast>>?> podcasts({
    String? ifNoneMatch,
    Duration? timeout,
  }) async => Fetched(_library.allPodcasts, null);

  @override
  Future<Podcast> subscribe(String feedUrl, {Duration? timeout}) =>
      _library.subscribe(feedUrl);

  @override
  Future<List<DirectoryPodcast>> searchDirectory(
    String query, {
    Duration? timeout,
  }) async {
    final podcast = _library.podcast(1)!;
    return [
      (
        feedUrl: podcast.feedUrl,
        title: podcast.title,
        author: podcast.author,
        imageUrl: null,
        subscribed: podcast.subscribed,
      ),
      const (
        feedUrl: 'https://paper-planes.example/feed.xml',
        title: 'Papírová letadla',
        author: 'Tereza Vichrová',
        imageUrl: 'https://podcast.example/1/cover.png',
        subscribed: false,
      ),
      const (
        feedUrl: 'https://night-train.example/feed.xml',
        title: 'Malý průvodce po zapomenutých nádražích a nočních vlacích',
        author: 'Klára Červenková a Klub přátel dálkových vlaků',
        imageUrl: null,
        subscribed: false,
      ),
    ];
  }

  @override
  Future<PodcastPreview> previewPodcast(
    String feedUrl, {
    Duration? timeout,
  }) async => PodcastPreview(
    description:
        'Kdo vymýšlí tvary křídel a proč některá letadla létají tak potichu? '
        'Každou středu vyrážíme z dílny u letiště za lidmi, kteří staví modely, '
        'opravují větroně nebo se učí létat. Na konci dílu si spolu složíme '
        'letadlo z papíru a vyzkoušíme, jak daleko doletí.',
    link: 'https://paper-planes.example',
    episodeCount: 148,
    episodes: [
      for (final (i, (title, minutes)) in [
        ('Jak se létá nad zimní krajinou', 45),
        ('V dílně u stavitele větroňů', 35),
        ('Co prozradí tvar křídla', 31),
        ('První let bez učitele', 41),
        ('Závody papírových vlaštovek', 26),
      ].indexed)
        (
          title: title,
          publishedAt: DateTime.utc(2026, 12, 23 - 7 * i, 12),
          durationS: minutes * 60,
        ),
    ],
  );

  @override
  Future<void> unsubscribe(int podcastId, {Duration? timeout}) =>
      _library.unsubscribe(podcastId);

  @override
  Future<void> setShowInNewEpisodes(
    int podcastId,
    bool show, {
    Duration? timeout,
  }) => _library.setShowInNewEpisodes(podcastId, show);

  @override
  Future<void> setPickedForWatch(
    int episodeId,
    bool picked, {
    Duration? timeout,
  }) => _library.setPickedForWatch(episodeId, picked);

  @override
  Future<Fetched<List<Episode>>?> episodes(
    int podcastId, {
    String? ifNoneMatch,
    Duration? timeout,
  }) async {
    final podcast = _library.podcast(podcastId);
    if (podcast == null) throw ApiException(404, 'Podcast not found');
    final etag = '"${podcast.id}-${podcast.episodesVersion}"';
    if (etag == ifNoneMatch) return null;
    return Fetched(_library.episodesOf(podcastId), etag);
  }

  @override
  Future<List<int>> searchPodcast(
    int podcastId,
    String query, {
    bool? played,
    Duration? timeout,
  }) => _search(_library.episodesOf(podcastId), query, played);

  @override
  Future<List<int>> searchAll(
    String query, {
    bool? played,
    Duration? timeout,
  }) => _search(
    [
      for (final podcast in _library.podcasts)
        ..._library.episodesOf(podcast.id),
    ],
    query,
    played,
  );

  Future<List<int>> _search(
    List<Episode> episodes,
    String query,
    bool? played,
  ) async {
    final words = podcastSearchWords(query);
    return [
      for (final episode in episodes)
        if ((played == null ||
                _library.stateOf(episode.id).isPlayed == played) &&
            podcastTitleMatches(
              '${episode.title} ${await _library.description(episode.id)}',
              words,
            ))
          episode.id,
    ];
  }

  @override
  Future<({Episode episode, String description})> episode(
    int episodeId, {
    Duration? timeout,
  }) async {
    final episode = _library.episode(episodeId);
    if (episode == null) throw ApiException(404, 'Episode not found');
    return (
      episode: episode,
      description: await _library.description(episodeId),
    );
  }

  @override
  Future<Fetched<StateSnapshot>?> fetchState({
    String? ifNoneMatch,
    Duration? timeout,
    Duration? wait,
    Completer<void>? abort,
  }) async => Fetched(
    StateSnapshot(
      episodes: _library.states,
      queue: _library.queueState,
      watch: _library.watch,
      serverTime: nowUtc(),
    ),
    null,
  );

  @override
  Future<StatePushResult> pushState({
    String? serverId,
    List<EpisodeState> episodes = const [],
    QueueState? queue,
    Duration? timeout,
  }) async {
    final known = <EpisodeState>[];
    final unknown = <int>[];
    for (final state in episodes) {
      if (_library.episode(state.episodeId) == null) {
        unknown.add(state.episodeId);
      } else {
        known.add(state);
      }
    }
    _library.applyChanges(known, queue: queue);
    return StatePushResult(
      episodes: [for (final state in known) _library.stateOf(state.episodeId)],
      queue: queue == null ? null : _library.queueState,
      unknown: unknown,
    );
  }

  @override
  Future<EpisodeState?> episodeState(int episodeId, {Duration? timeout}) async {
    final state = _library.stateOf(episodeId);
    return state.updatedAt == oldestTime ? null : state;
  }

  @override
  Future<RefreshStatus?> refresh({Duration? timeout}) async {
    _library.refreshFeeds();
    return null;
  }

  @override
  Future<RefreshStatus> refreshStatus() async =>
      (running: false, done: 0, total: 0);

  @override
  Future<void> refreshPodcast(int podcastId, {Duration? timeout}) async {
    _library.refreshPodcast(podcastId);
  }

  @override
  Future<Uint8List> episodeThumbnail(
    int episodeId,
    String imageUrl, {
    Duration? timeout,
  }) async {
    thumbnailRequests.add(episodeId);
    throw ApiException(502, 'episode image unavailable');
  }

  @override
  Future<String> exportOpml({Duration? timeout}) async =>
      '<opml version="2.0"><body/></opml>';

  @override
  Future<OpmlImportResult> importOpml(String opml, {Duration? timeout}) async =>
      const OpmlImportResult(added: 1, existing: 0, failed: []);
}

import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import '../core/api.dart';
import '../core/models.dart';
import '../ui/podcast_search.dart';
import 'errors.dart';
import 'journal.dart';
import 'library_cache.dart';

part 'writes.dart';

class PodcastTools {
  PodcastTools({
    required ApiClient api,
    required this.serverUrl,
    required this.journal,
    this._clock = nowUtc,
    this._token,
  }) : _api = api,
       _cache = LibraryCache(api);

  final ApiClient _api;
  final LibraryCache _cache;
  final DateTime Function() _clock;
  final String? _token;
  final String serverUrl;
  final ChangeJournal journal;

  Future<Json> call(String name, Json args) async {
    try {
      final result = await (switch (name) {
        'podcast_list' => _podcastList(args),
        'podcast_get' => _podcastGet(args['podcastId'] as int),
        'directory_search' => _directorySearch(_query(args)),
        'episode_list' => _episodeList(args),
        'episode_search' => _episodeSearch(args, _query(args)),
        'episode_get' => _episodeGet(args['episodeId'] as int),
        'queue_get' => _queueGet(),
        'in_progress_list' => _inProgressList(_limit(args)),
        'new_episodes_list' => _newEpisodesList(args),
        'changes_list' => _changesList(_limit(args)),
        'podcast_subscribe' => _subscribe(args['feedUrl'] as String),
        'podcast_unsubscribe' => _unsubscribe(args['podcastId'] as int),
        'podcast_update' => _podcastUpdate(
          args['podcastId'] as int,
          args['showInNewEpisodes'] as bool,
        ),
        'podcast_refresh' => _refresh(args['podcastId'] as int?),
        'episode_update' => _episodeUpdate(args),
        'queue_set' => _queueSet(args),
        'change_undo' => _undo(args['changeId'] as int),
        _ => throw invalidInput('Unknown tool.'),
      });
      return _redact(result) as Json;
    } on ApiException catch (error) {
      if (error.statusCode == 409) _cache.clear(error.serverId);
      rethrow;
    } on ToolFailure catch (error) {
      if (_token == null) rethrow;
      throw ToolFailure(
        error.code,
        _redact(error.message) as String,
        _redact(error.details) as Json,
      );
    }
  }

  Object? _redact(Object? value) {
    final token = _token;
    if (token == null) return value;
    return switch (value) {
      String() => value.replaceAll(token, '[redacted]'),
      Json() => value.map((key, item) => MapEntry(key, _redact(item))),
      Iterable<Object?>() => value.map(_redact).toList(),
      _ => value,
    };
  }

  String _scope(ListeningState state) =>
      jsonEncode([serverUrl, state.serverId]);

  Future<Json> _podcastList(Json args) async {
    await _cache.state();
    final podcasts =
        (await _cache.podcasts()).values
            .where(
              (podcast) =>
                  podcast.subscribed || args['includeUnsubscribed'] == true,
            )
            .toList()
          ..sort(_comparePodcasts);
    return {'podcasts': podcasts.map(_podcastSummary).toList()};
  }

  Future<Json> _podcastGet(int id) async {
    await _cache.state();
    final podcast = await _requirePodcast(id);
    return {
      'podcast': {
        ..._podcastSummary(podcast),
        'description': podcast.description,
      },
    };
  }

  Future<Podcast> _requirePodcast(int id) async =>
      (await _cache.podcasts())[id] ?? (throw _podcastMissing);

  Future<Json> _directorySearch(String query) async {
    try {
      final matches = await _api.searchDirectory(query);
      return {
        'podcasts': [
          for (final item in matches.take(25))
            {
              'feedUrl': item.feedUrl,
              'title': item.title,
              'author': item.author,
              'subscribed': item.subscribed,
            },
        ],
      };
    } on ApiException catch (error) {
      if (error.statusCode == 404 || error.statusCode == 502) {
        throw const ToolFailure(
          'server',
          'Podcast directory search is disabled or unavailable.',
        );
      }
      rethrow;
    }
  }

  Future<Json> _episodeList(Json args) async {
    final id = args['podcastId'] as int;
    final state = await _cache.state();
    final podcasts = await _cache.podcasts();
    final episodes = await _cache.episodes(id, podcasts[id]?.episodesVersion);
    final view = _EpisodeView(state, podcasts, _clock());
    final statuses = _statuses(args);
    return _page(
      args,
      episodes.where((episode) => view.keeps(episode, statuses)),
      view,
    );
  }

  Future<Json> _episodeSearch(Json args, String query) async {
    final state = await _cache.state();
    final podcasts = await _cache.podcasts();
    final view = _EpisodeView(state, podcasts, _clock());
    final statuses = _statuses(args);
    final played = _playedFilter(statuses);
    final words = podcastSearchWords(query);
    if (args['podcastId'] case final int id) {
      final ids = await _api.searchPodcast(id, query, played: played);
      final episodes = await _cache.episodes(id, podcasts[id]?.episodesVersion);
      final byId = {for (final episode in episodes) episode.id: episode};
      return {
        'episodes': [
          for (final id in ids)
            if (byId[id] case final Episode episode
                when view.keeps(episode, statuses))
              {
                ...view.summary(episode),
                'match': podcastTitleMatches(episode.title, words)
                    ? 'title'
                    : 'description',
              },
        ],
      };
    }
    final subscribed = podcasts.values.where((podcast) => podcast.subscribed);
    final episodes = await _cache.episodeLists(subscribed);
    final descriptions = await _api.searchAll(query, played: played);
    final matches = matchLibraryEpisodes(
      episodes.where((episode) => view.keeps(episode, statuses)),
      words,
      descriptions.toSet(),
      {},
    );
    return {
      'episodes': [
        for (final (index, episode) in matches.episodes.indexed)
          {
            ...view.summary(episode),
            'match': index < matches.titleMatches ? 'title' : 'description',
          },
      ],
    };
  }

  Future<Json> _episodeGet(int id) async {
    final state = await _cache.state();
    final podcasts = await _cache.podcasts();
    final detail = await _api.episode(id);
    return {
      'episode': {
        ..._EpisodeView(state, podcasts, _clock()).summary(detail.episode),
        'enclosureUrl': detail.episode.enclosureUrl,
        'description': detail.description,
      },
    };
  }

  Future<Json> _queueGet() async {
    final state = await _cache.state();
    final ids = state.visibleQueue.toList();
    final podcasts = ids.isEmpty
        ? const <int, Podcast>{}
        : await _cache.podcasts();
    final episodes = ids.isEmpty
        ? const <Episode>[]
        : await _cache.episodeLists(podcasts.values);
    return {
      'episodes': _queueSummaries(
        _EpisodeView(state, podcasts, _clock()),
        ids,
        episodes,
      ),
      'updatedAt': _time(state.queue?.updatedAt),
    };
  }

  Future<Json> _inProgressList(int limit) async {
    final state = await _cache.state();
    final progress =
        state.episodes.values.where((item) => item.isInProgress).toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    if (progress.isEmpty) return {'episodes': <Json>[]};
    final podcasts = await _cache.podcasts();
    final episodes = await _cache.episodeLists(podcasts.values);
    final byId = {for (final episode in episodes) episode.id: episode};
    final view = _EpisodeView(state, podcasts, _clock());
    return {
      'episodes': progress
          .map((item) => byId[item.episodeId])
          .nonNulls
          .take(limit)
          .map((episode) => view.summary(episode, remaining: true))
          .toList(),
    };
  }

  Future<Json> _newEpisodesList(Json args) async {
    final state = await _cache.state();
    final podcasts = await _cache.podcasts();
    final available = await _cache.episodeLists(
      podcasts.values.where(
        (item) => item.subscribed && item.showInNewEpisodes,
      ),
    );
    final now = _clock();
    final episodes =
        available
            .where(
              (episode) =>
                  !episode.removedFromFeed &&
                  labelledNew(episode, state.stateOf(episode.id), now: now),
            )
            .toList()
          ..sort(_compareNewEpisodes);
    return _page(args, episodes, _EpisodeView(state, podcasts, now));
  }

  Future<Json> _changesList(int limit) async {
    final state = await _cache.state();
    return {'changes': journal.recent(_scope(state), limit)};
  }

  Future<Json> _refresh(int? id) async {
    if (id == null) {
      final progress = await _api.refresh();
      if (progress == null) {
        throw const ToolFailure(
          'server',
          'The server did not return feed refresh progress.',
        );
      }
      return {
        'running': progress.running,
        'done': progress.done,
        'total': progress.total,
      };
    }
    await _cache.state(forWrite: true);
    if (!(await _requirePodcast(id)).subscribed) throw _refreshMissing;
    await _cache.state(forWrite: true);
    await _api.refreshPodcast(id);
    await _cache.state(forWrite: true);
    final podcast = await _requirePodcast(id);
    return {
      'lastSuccessAt': _time(podcast.lastSuccessAt),
      'lastError': podcast.lastError,
      'episodeCount': podcast.episodeCount,
    };
  }
}

const _podcastMissing = ToolFailure(
  'not_found',
  'Podcast is not listed. Use podcast_subscribe with its feed URL or change_undo to restore a recorded unsubscribe.',
);

const _refreshMissing = ToolFailure(
  'not_found',
  'Subscribe to the podcast before refreshing it.',
);

String? _time(DateTime? time) => time == null ? null : formatTime(time);

String _query(Json args) {
  final value = (args['query'] as String).trim();
  final length = value.runes.length;
  if (length < 2 || length > 200 || value.contains('\u0000')) {
    throw invalidInput('Query must contain 2–200 characters after trimming.');
  }
  return value;
}

Set<String>? _statuses(Json args) =>
    (args['status'] as List?)?.cast<String>().toSet();

bool? _playedFilter(Set<String>? statuses) {
  if (statuses == null) return null;
  if (!statuses.contains('played')) return false;
  return statuses.length == 1 ? true : null;
}

int _limit(Json args) => args['limit'] as int? ?? 50;

Json _page(Json args, Iterable<Episode> episodes, _EpisodeView view) {
  final limit = _limit(args);
  final offset = args['offset'] as int? ?? 0;
  final page = episodes.skip(offset).take(limit + 1).toList();
  return {
    'episodes': page.take(limit).map(view.summary).toList(),
    if (page.length > limit) 'nextOffset': offset + limit,
  };
}

List<Json> _queueSummaries(
  _EpisodeView view,
  Iterable<int> ids,
  Iterable<Episode> episodes,
) {
  final byId = {
    for (final episode in episodes)
      if (view.queue.contains(episode.id)) episode.id: episode,
  };
  return [
    for (final id in ids)
      if (byId[id] case final Episode episode) view.summary(episode),
  ];
}

Json _podcastSummary(Podcast podcast) => {
  'id': podcast.id,
  'title': podcast.title,
  'author': podcast.author,
  'feedUrl': podcast.feedUrl,
  'link': podcast.link,
  'subscribed': podcast.subscribed,
  'showInNewEpisodes': podcast.showInNewEpisodes,
  'episodeCount': podcast.episodeCount,
  'playedCount': podcast.playedCount,
  'lastSuccessAt': _time(podcast.lastSuccessAt),
  'lastError': podcast.lastError,
};

int _comparePodcasts(Podcast a, Podcast b) {
  final played = b.playedCount.compareTo(a.playedCount);
  if (played != 0) return played;
  final title = a.title.toLowerCase().compareTo(b.title.toLowerCase());
  return title == 0 ? a.id.compareTo(b.id) : title;
}

int _compareNewEpisodes(Episode a, Episode b) {
  final date = b.publishedAt!.compareTo(a.publishedAt!);
  return date == 0 ? b.id.compareTo(a.id) : date;
}

class _EpisodeView {
  _EpisodeView(this.state, this.podcasts, this.now)
    : queue = state.visibleQueue.toSet();

  final ListeningState state;
  final Map<int, Podcast> podcasts;
  final DateTime now;
  final Set<int> queue;

  bool keeps(Episode episode, Set<String>? statuses) =>
      statuses == null ||
      statuses.contains(_status(episode, state.stateOf(episode.id)));

  String _status(Episode episode, EpisodeState current) {
    if (current.isFinished) return current.status.json;
    if (current.isInProgress) return 'inProgress';
    return labelledNew(episode, current, now: now) ? 'new' : 'unplayed';
  }

  Json summary(Episode episode, {bool remaining = false}) {
    final current = state.stateOf(episode.id);
    final duration = episodeDuration(episode, current);
    final position = Duration(milliseconds: current.positionMs);
    return {
      'id': episode.id,
      'podcastId': episode.podcastId,
      'podcastTitle': podcasts[episode.podcastId]?.title,
      'title': episode.title,
      'publishedAt': _time(episode.publishedAt),
      'durationSeconds': duration?.inSeconds,
      'positionSeconds': position.inSeconds,
      'status': _status(episode, current),
      'inQueue': queue.contains(episode.id),
      if (episode.removedFromFeed) 'removedFromFeed': true,
      if (remaining && duration != null && duration >= position)
        'remainingSeconds': (duration - position).inSeconds,
    };
  }
}

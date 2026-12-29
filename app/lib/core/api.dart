import 'dart:async';
import 'dart:typed_data';

import 'models.dart';

typedef RefreshStatus = ({bool running, int done, int total});

class ApiException implements Exception {
  ApiException(this.statusCode, this.message, {this.serverId});

  final String? serverId;
  final int statusCode;
  final String message;

  @override
  String toString() => 'ApiException($statusCode, $message)';
}

/// No connection, DNS failure or timeout: the caller keeps its changes and retries later.
class OfflineException implements Exception {
  OfflineException([this.cause]);

  final Object? cause;

  @override
  String toString() => 'OfflineException($cause)';
}

/// The server cannot hold state requests, for example because it is older.
class StateWaitUnsupported implements Exception {
  const StateWaitUnsupported();
}

class Fetched<T> {
  const Fetched(this.value, this.etag);

  final T value;
  final String? etag;
}

class LoginResult {
  const LoginResult({
    required this.token,
    required this.deviceId,
    this.serverId,
  });

  final String token;
  final int deviceId;
  final String? serverId;
}

class StateSnapshot {
  const StateSnapshot({
    required this.episodes,
    required this.queue,
    required this.serverTime,
    this.serverId,
  });

  final List<EpisodeState> episodes;
  final QueueState? queue;
  final DateTime serverTime;
  final String? serverId;
}

class StatePushResult {
  const StatePushResult({
    required this.episodes,
    required this.queue,
    required this.unknown,
    this.future = const {},
    this.serverId,
  });

  final List<EpisodeState> episodes;
  final QueueState? queue;
  final List<int> unknown;

  /// Null identifies a skipped queue.
  final Set<int?> future;
  final String? serverId;
}

class OpmlImportResult {
  const OpmlImportResult({
    required this.added,
    required this.existing,
    required this.failed,
  });

  final int added;
  final int existing;
  final List<({String feedUrl, String error})> failed;
}

typedef DirectoryPodcast = ({
  String feedUrl,
  String title,
  String author,
  String? imageUrl,
  bool subscribed,
});

typedef PreviewEpisode = ({
  String title,
  DateTime? publishedAt,
  int? durationS,
});

class PodcastPreview {
  const PodcastPreview({
    required this.description,
    required this.link,
    required this.episodeCount,
    required this.episodes,
  });

  final String description;
  final String? link;
  final int episodeCount;
  final List<PreviewEpisode> episodes;

  factory PodcastPreview.fromJson(Map<String, Object?> json) => PodcastPreview(
    description: json['description'] as String,
    link: json['link'] as String?,
    episodeCount: json['episode_count'] as int,
    episodes: [
      for (final e in (json['episodes'] as List).cast<Map<String, Object?>>())
        (
          title: e['title'] as String,
          publishedAt: switch (e['published_at']) {
            null => null,
            int ms => utcFromMs(ms),
            final value => DateTime.parse(value as String).toUtc(),
          },
          durationS: e['duration_s'] as int?,
        ),
    ],
  );
}

abstract interface class ApiClient {
  /// Null means not modified since [ifNoneMatch].
  Future<Fetched<List<Podcast>>?> podcasts({
    String? ifNoneMatch,
    Duration? timeout,
  });

  Future<Podcast> subscribe(String feedUrl, {Duration? timeout});

  Future<PodcastPreview> previewPodcast(String feedUrl, {Duration? timeout});

  Future<List<DirectoryPodcast>> searchDirectory(
    String query, {
    Duration? timeout,
  });

  Future<void> unsubscribe(int podcastId, {Duration? timeout});

  Future<void> setShowInNewEpisodes(
    int podcastId,
    bool show, {
    Duration? timeout,
  });

  /// Null means not modified since [ifNoneMatch].
  Future<Fetched<List<Episode>>?> episodes(
    int podcastId, {
    String? ifNoneMatch,
    Duration? timeout,
  });

  Future<List<int>> searchPodcast(
    int podcastId,
    String query, {
    bool? played,
    Duration? timeout,
  });

  Future<List<int>> searchAll(String query, {bool? played, Duration? timeout});

  Future<({Episode episode, String description})> episode(
    int episodeId, {
    Duration? timeout,
  });

  Future<Uint8List> episodeThumbnail(
    int episodeId,
    String imageUrl, {
    Duration? timeout,
  });

  Future<Fetched<StateSnapshot>?> fetchState({
    String? ifNoneMatch,
    Duration? timeout,
    Duration? wait,
    Completer<void>? abort,
  });

  Future<StatePushResult> pushState({
    String? serverId,
    List<EpisodeState> episodes = const [],
    QueueState? queue,
    Duration? timeout,
  });

  Future<EpisodeState?> episodeState(int episodeId, {Duration? timeout});

  Future<RefreshStatus?> refresh({Duration? timeout});
  Future<RefreshStatus> refreshStatus();
  Future<void> refreshPodcast(int podcastId, {Duration? timeout});

  Future<String> exportOpml({Duration? timeout});

  Future<OpmlImportResult> importOpml(String opml, {Duration? timeout});
}

Future<List<R>> fetchAll<T, R>(
  Iterable<T> input,
  Future<R> Function(T) read, {
  int workers = 4,
}) async {
  final items = input.iterator;
  final results = <R?>[];
  var failed = false;
  Future<void> worker() async {
    while (!failed && items.moveNext()) {
      final index = results.length;
      results.add(null);
      try {
        results[index] = await read(items.current);
      } on Object {
        failed = true;
        rethrow;
      }
    }
  }

  await Future.wait([for (var i = 0; i < workers; i++) worker()]);
  return results.cast<R>();
}

import '../core/api.dart';
import '../core/models.dart';
import 'errors.dart';

class ListeningState {
  ListeningState(StateSnapshot snapshot, this.serverId)
    : episodes = {
        for (final state in snapshot.episodes) state.episodeId: state,
      },
      queue = snapshot.queue;

  final String serverId;
  final Map<int, EpisodeState> episodes;
  final QueueState? queue;

  EpisodeState stateOf(int id) => episodes[id] ?? EpisodeState.initial(id);

  Iterable<int> get visibleQueue => (queue?.episodeIds ?? const <int>[]).where(
    (id) => !stateOf(id).isFinished,
  );
}

class LibraryCache {
  LibraryCache(this.api);

  final ApiClient api;
  Fetched<ListeningState>? _state;
  Fetched<Map<int, Podcast>>? _podcasts;
  final _episodes = <int, ({String? version, Fetched<List<Episode>> data})>{};

  void clear() {
    _state = null;
    _podcasts = null;
    _episodes.clear();
  }

  Future<ListeningState> state() async {
    final response = await api.fetchState(ifNoneMatch: _state?.etag);
    if (response == null) return _state!.value;
    final id = response.value.serverId;
    if (id == null || id.isEmpty) {
      throw const FormatException('Missing server ID');
    }
    final previous = _state?.value.serverId;
    final changed = previous != null && id != previous;
    if (changed) clear();
    final state = ListeningState(response.value, id);
    _state = Fetched(state, response.etag);
    if (changed) throw serverChanged;
    return state;
  }

  Future<Map<int, Podcast>> podcasts({bool forWrite = false}) async {
    final response = await api.podcasts(ifNoneMatch: _podcasts?.etag);
    if (response != null) {
      _podcasts = Fetched({
        for (final podcast in response.value) podcast.id: podcast,
      }, response.etag);
    }
    final podcasts = _podcasts!.value;
    // Podcast writes have no server-side identity check, so the list they act on must come from the checked server.
    if (forWrite) await state();
    return podcasts;
  }

  Future<List<Episode>> episodes(int podcastId, String? version) async {
    final previous = _episodes[podcastId];
    if (version != null && previous != null && previous.version == version) {
      return previous.data.value;
    }
    final response = await api.episodes(
      podcastId,
      ifNoneMatch: previous?.data.etag,
    );
    final data = response ?? previous!.data;
    _episodes[podcastId] = (version: version, data: data);
    return data.value;
  }

  Future<Iterable<Episode>> episodeLists(Iterable<Podcast> podcasts) async {
    final lists = await fetchAll(
      podcasts,
      (podcast) => episodes(podcast.id, podcast.episodesVersion),
    );
    return lists.expand((list) => list);
  }
}

Future<List<R>> fetchAll<T, R>(
  Iterable<T> input,
  Future<R> Function(T) read,
) async {
  final items = input.toList();
  final results = List<R?>.filled(items.length, null);
  var next = 0;
  Future<void> worker() async {
    while (next < items.length) {
      final index = next++;
      results[index] = await read(items[index]);
    }
  }

  await Future.wait([for (var i = 0; i < 4; i++) worker()]);
  return results.cast<R>();
}

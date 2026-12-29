import 'dart:convert';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../core/api.dart';
import '../core/models.dart';
import '../core/sync.dart';
import 'http_api_client.dart';
import 'local_catalogue.dart';
import 'local_store.dart';
import 'podcast_documents.dart';
import 'sqflite_library.dart';

class CatalogueChanged implements Exception {
  const CatalogueChanged();
}

class ServerTransfer {
  ServerTransfer(this.store, this.server, this.transfer);

  final LocalStore store;
  final HttpApiClient server;
  final LibraryTransfer transfer;
  final ids = <int, int>{};
  final _sent = <int, String>{};
  final _unsubscribed = <int, Podcast>{};
  final _lists = <int, List<Episode>>{};
  late List<Podcast> _podcasts;

  Future<List<(Podcast, String)>> _catalogue(Transaction txn) async {
    // Aliases and ambiguous hashes only grow and can change without a new episode list.
    final counts = await txn.rawQuery('''
      SELECT podcast_id, count(*) AS entries FROM (
        SELECT podcast_id FROM local_feed_aliases UNION ALL
        SELECT podcast_id FROM local_ambiguous_guids
      ) GROUP BY podcast_id''');
    final extras = {
      for (final row in counts) row['podcast_id']: row['entries'],
    };
    return [
      for (final p in await LocalCatalogue.listed(txn))
        (
          p,
          jsonEncode([
            p.feedUrl,
            p.title,
            p.author,
            p.description,
            p.imageUrl,
            p.link,
            p.subscribed,
            p.showInNewEpisodes,
            p.episodesVersion,
            extras[p.id],
          ]),
        ),
    ];
  }

  Future<void> sendChanges() async {
    if (!transfer.move) return;
    final podcasts = await store.db.transaction(_catalogue);
    transfer.check();
    var done = 0;
    if (_sent.isEmpty) transfer.onProgress?.call(0, podcasts.length);
    for (final (p, revision) in podcasts) {
      if (_sent[p.id] != revision) {
        int? sample;
        try {
          await for (final part in podcastDocuments(store.db, p)) {
            transfer.check();
            final remote = await server.importPodcast(part.bytes);
            transfer.check();
            if (remote.length != part.ids.length ||
                remote.any((id) => id <= 0)) {
              throw const TransferFailed();
            }
            ids.addAll(Map.fromIterables(part.ids, remote));
            if (remote.isNotEmpty) sample ??= remote.first;
          }
        } on ApiException catch (error) {
          throw switch (error.statusCode) {
            404 => const TransferFailed(unsupported: true),
            400 || 422 => TransferFailed(title: p.title),
            _ => const TransferFailed(),
          };
        }
        if (!p.subscribed && sample != null) _unsubscribed[sample] = p;
        _sent[p.id] = revision;
      }
      done++;
      if (!transfer.finishing) transfer.onProgress?.call(done, podcasts.length);
    }
  }

  Future<void> _fetchLists(Iterable<int> podcastIds) async {
    await fetchAll(podcastIds, (id) async {
      transfer.check();
      _lists[id] = (await server.episodes(id))!.value;
    });
  }

  Future<void> fetchCopy() async {
    transfer.check();
    _podcasts = (await server.podcasts())!.value.toList();
    _lists.clear();
    await _fetchLists(_podcasts.map((p) => p.id));
    // An unsubscribed show only becomes visible after the first state push.
    final missing = _unsubscribed.keys.toSet();
    if (missing.isNotEmpty) {
      for (final list in _lists.values) {
        missing.removeAll(list.map((e) => e.id));
      }
      final hidden = <int, Podcast>{};
      for (final episode in missing) {
        transfer.check();
        final id = (await server.episode(episode)).episode.podcastId;
        if (!_lists.containsKey(id)) hidden[id] ??= _unsubscribed[episode]!;
      }
      await _fetchLists(hidden.keys);
      for (final MapEntry(key: id, value: podcast) in hidden.entries) {
        _podcasts.add(
          podcast.copyWith(
            id: id,
            episodeCount: _lists[id]!.length,
            episodesVersion: '',
          ),
        );
      }
    }
    transfer.check();
  }

  Future<LocalSnapshot> install(
    SqfliteLibrary library,
    LoginResult result,
    String deviceName,
  ) async {
    final states = <int, EpisodeState>{};
    QueueState? queue;

    int translate(int id) => ids[id] ?? (throw const CatalogueChanged());

    Future<void> verify(Transaction txn) async {
      final podcasts = await _catalogue(txn);
      if (podcasts.any((row) => _sent[row.$1.id] != row.$2)) {
        throw const CatalogueChanged();
      }
      for (final state in library.states) {
        final id = translate(state.episodeId);
        if (states[id] case final previous?) {
          if (!state.isNewerThan(previous)) continue;
        }
        states[id] = EpisodeState(
          episodeId: id,
          positionMs: state.positionMs,
          status: state.status,
          durationMs: state.durationMs,
          updatedAt: state.updatedAt,
        );
      }
      if (library.queueState case final q?) {
        queue = QueueState(
          episodeIds: q.episodeIds.map(translate).toSet().toList(),
          updatedAt: q.updatedAt,
        );
      }
    }

    return store.installLibrary(
      result.serverId!,
      local: false,
      login: {
        MetaKey.serverUrl: server.serverUrl,
        MetaKey.deviceName: deviceName,
        MetaKey.token: result.token,
      },
      verify: transfer.move ? verify : null,
      populate: (txn) async {
        await store.replacePodcasts(_podcasts, {}, transaction: txn);
        for (final p in _podcasts) {
          await LocalStore.writeEpisodes(
            txn,
            p.id,
            _lists[p.id]!,
            EpisodeListInfo(p.episodesVersion, null),
          );
        }
        await store.writeStates(
          states.values,
          queue: queue,
          pending: {...states.keys, if (queue != null) null},
          transaction: txn,
        );
        return LocalSnapshot(
          podcasts: _podcasts,
          episodes: _lists.values.expand((list) => list).toList(),
          states: states.values.toList(),
          pendingStates: states.keys.toSet(),
          clockRejections: const {},
          queue: queue,
          queuePending: queue != null,
          episodeLists: {
            for (final p in _podcasts)
              p.id: EpisodeListInfo(p.episodesVersion, null),
          },
        );
      },
    );
  }
}

import 'dart:convert';
import 'dart:math';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../core/api.dart';
import '../core/models.dart';
import 'feed_library.dart';
import 'local_store.dart';

typedef CatalogueRow = Map<String, Object?>;
typedef FeedTarget = ({
  String url,
  String? etag,
  String? lastModified,
  int failures,
  Duration backoff,
});

class LocalCatalogue {
  LocalCatalogue(this._db, this.libraryId);

  final Database _db;
  final String libraryId;

  Future<T> _write<T>(Future<T> Function(Transaction) action) =>
      _db.transaction((txn) async {
        final rows = await txn.rawQuery(
          'SELECT 1 FROM meta WHERE key = ? AND value = ?',
          [MetaKey.serverId, libraryId],
        );
        if (rows.isEmpty) throw ApiException(409, 'library changed');
        return action(txn);
      });

  static const _podcastSelect = '''
    SELECT p.id, p.feed_url, p.title, p.author, p.description, p.image_url, p.link,
      p.subscribed, p.show_in_new_episodes, p.last_success_at, p.last_error,
      CAST(p.episodes_version AS TEXT) AS episodes_version,
      count(e.id) AS episode_count, count(s.episode_id) AS states,
      count(CASE WHEN s.status = 'played' THEN 1 END) AS played_count
    FROM local_podcasts p LEFT JOIN local_episodes e ON e.podcast_id = p.id
    LEFT JOIN episode_states s ON s.episode_id = e.id''';

  Future<Podcast> _podcast(Transaction txn, int id) async {
    final rows = await txn.rawQuery(
      '$_podcastSelect WHERE p.id = ? GROUP BY p.id',
      [id],
    );
    return LocalStore.podcastFromRow(rows.single);
  }

  Future<List<Podcast>> podcasts() => _db.transaction(listed);

  static Future<List<Podcast>> listed(
    Transaction txn, {
    bool includeHidden = false,
  }) async {
    final queue = await txn.query('queue', columns: ['episode_ids']);
    final ids = [for (final row in queue) ...LocalStore.queuedIds(row)];
    final shows = await txn.rawQuery(
      'SELECT DISTINCT podcast_id FROM local_episodes WHERE id IN (${ids.join(',')})',
    );
    final queued = {for (final row in shows) row['podcast_id'] as int};
    final rows = await txn.rawQuery(
      '$_podcastSelect GROUP BY p.id ORDER BY played_count DESC, p.id',
    );
    return [
      for (final row in rows)
        if (includeHidden ||
            row['subscribed'] == 1 ||
            row['states'] != 0 ||
            queued.contains(row['id']))
          LocalStore.podcastFromRow(row),
    ];
  }

  Future<void> updatePodcast(int id, CatalogueRow values) =>
      _write((txn) async {
        if (await txn.update(
              'local_podcasts',
              values,
              where: 'id = ?',
              whereArgs: [id],
            ) ==
            0) {
          throw ApiException(404, 'podcast not found');
        }
      });

  Future<Set<String>> subscribedAliases() async {
    final rows = await _db.rawQuery('''
      SELECT a.url FROM local_feed_aliases a JOIN local_podcasts p
      ON p.id = a.podcast_id WHERE p.subscribed = 1''');
    return {for (final row in rows) row['url'] as String};
  }

  Future<int?> _owner(Transaction txn, String url) async {
    final rows = await txn.query(
      'local_feed_aliases',
      columns: ['podcast_id'],
      where: 'url = ?',
      whereArgs: [url],
    );
    return rows.firstOrNull?['podcast_id'] as int?;
  }

  Future<Podcast?> resubscribe(String url, DateTime now) => _write((txn) async {
    final id = await _owner(txn, url);
    if (id == null) return null;
    await txn.update(
      'local_podcasts',
      {'subscribed': 1, 'next_refresh_at': now.millisecondsSinceEpoch},
      where: 'id = ? AND subscribed = 0',
      whereArgs: [id],
    );
    return _podcast(txn, id);
  });

  Future<({Episode episode, String description})> episode(int id) async {
    final rows = await _db.rawQuery(
      'SELECT ${LocalStore.episodeColumns}, description FROM local_episodes WHERE id = ?',
      [id],
    );
    if (rows.isEmpty) throw ApiException(404, 'episode not found');
    return (
      episode: LocalStore.episodeFromRow(rows.single),
      description: rows.single['description'] as String,
    );
  }

  Future<void> checkImage(int id, String address) async {
    final rows = await _db.rawQuery(
      'SELECT 1 FROM local_episodes WHERE id = ? AND image_url = ?',
      [id, address],
    );
    if (rows.isEmpty) throw ApiException(404, 'image not found');
  }

  static Future<CatalogueRow> _listInfo(Transaction txn, int podcastId) async {
    final rows = await txn.query(
      'local_podcasts',
      columns: ['feed_episode_order', 'episodes_version'],
      where: 'id = ?',
      whereArgs: [podcastId],
    );
    if (rows.isEmpty) throw ApiException(404, 'podcast not found');
    return rows.single;
  }

  static void _sort(List<CatalogueRow> rows, CatalogueRow info) {
    final order =
        jsonDecode(info['feed_episode_order'] as String? ?? '[]') as List;
    final positions = {for (final (index, id) in order.indexed) id: index};
    int? date(CatalogueRow row) =>
        (row['published_at'] ?? row['estimated_publication']) as int?;
    rows.sort((a, b) {
      final first = date(a);
      final second = date(b);
      if (first != second) {
        if (first == null) return 1;
        if (second == null) return -1;
        return second.compareTo(first);
      }
      final left = a['id'] as int;
      final right = b['id'] as int;
      final byOrder = (positions[left] ?? order.length).compareTo(
        positions[right] ?? order.length,
      );
      return byOrder != 0 ? byOrder : right.compareTo(left);
    });
  }

  Future<Fetched<List<Episode>>?> episodes(int id, String? ifNoneMatch) =>
      _db.transaction((txn) => episodeList(txn, id, ifNoneMatch));

  static Future<Fetched<List<Episode>>?> episodeList(
    Transaction txn,
    int id,
    String? ifNoneMatch,
  ) async {
    final info = await _listInfo(txn, id);
    final etag = '"$id-${info['episodes_version']}"';
    if (ifNoneMatch == etag) return null;
    final rows = await txn.rawQuery(
      '''
          SELECT ${LocalStore.episodeColumns}, estimated_publication FROM local_episodes
          WHERE podcast_id = ?''',
      [id],
    );
    final sorted = rows.toList();
    _sort(sorted, info);
    return Fetched(sorted.map(LocalStore.episodeFromRow).toList(), etag);
  }

  Future<List<int>> search(
    int? id,
    List<String> words,
    bool? played,
  ) => _db.transaction((txn) async {
    final info = id == null ? null : await _listInfo(txn, id);
    final filter = switch (played) {
      null => '',
      true => "AND s.status = 'played'",
      false => "AND (s.status IS NULL OR s.status <> 'played')",
    };
    final scope = id == null
        ? 'e.podcast_id IN (SELECT id FROM local_podcasts WHERE subscribed = 1)'
        : 'e.podcast_id = ?';
    final found = <int, CatalogueRow>{};
    final inDescription = <int>{};
    for (var i = 0; i < words.length; i += 900) {
      final part = words.sublist(i, min(words.length, i + 900));
      final terms = List.filled(part.length, '(?)').join(',');
      final rows = await txn.rawQuery(
        '''
            WITH terms(word) AS (VALUES $terms)
            SELECT e.id, e.published_at, e.estimated_publication,
              EXISTS (SELECT 1 FROM terms WHERE instr(e.search_title, word) = 0) AS in_description
            FROM local_episodes e LEFT JOIN episode_states s ON s.episode_id = e.id
            WHERE $scope $filter AND NOT EXISTS (SELECT 1 FROM terms
              WHERE instr(e.search_title, word) = 0 AND instr(e.search_description, word) = 0)
            ORDER BY e.published_at DESC, e.id DESC''',
        [...part, ?id],
      );
      final matches = {for (final row in rows) row['id'] as int: row};
      if (i == 0) {
        found.addAll(matches);
      } else {
        found.removeWhere((key, _) => !matches.containsKey(key));
      }
      inDescription.addAll(
        matches.keys.where((key) => matches[key]!['in_description'] == 1),
      );
      if (found.isEmpty) break;
    }
    if (info == null) {
      return found.keys.where(inDescription.contains).take(100).toList();
    }
    final sorted = found.values.toList();
    _sort(sorted, info);
    return sorted.take(200).map((row) => row['id'] as int).toList();
  });

  Future<List<int>> targets(DateTime? due) async {
    final rows = await _db.query(
      'local_podcasts',
      columns: ['id'],
      where: due == null
          ? 'subscribed = 1'
          : 'subscribed = 1 AND (next_refresh_at <= ? OR next_refresh_at > ?)',
      whereArgs: due == null
          ? null
          : [
              due.millisecondsSinceEpoch,
              due.add(const Duration(hours: 24)).millisecondsSinceEpoch,
            ],
      orderBy: 'next_refresh_at, id',
    );
    return rows.map((row) => row['id'] as int).toList();
  }

  Future<FeedTarget?> claim(
    int id,
    DateTime now,
    Duration Function(int) delay, {
    required bool dueOnly,
  }) => _write((txn) async {
    final rows = await txn.query(
      'local_podcasts',
      columns: [
        'feed_url',
        'etag',
        'last_modified',
        'failures',
        'next_refresh_at',
      ],
      where: 'id = ? AND subscribed = 1',
      whereArgs: [id],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final remaining =
        (row['next_refresh_at'] as int) - now.millisecondsSinceEpoch;
    if (dueOnly &&
        remaining > 0 &&
        remaining <= const Duration(hours: 24).inMilliseconds) {
      return null;
    }
    final old = row['failures'] as int;
    final failures = min(old + 1, 63);
    final backoff = delay(failures);
    // A crash in a feed parser must not cause another crash on startup.
    await txn.update(
      'local_podcasts',
      {
        'failures': failures,
        'next_refresh_at': now.add(backoff).millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
    return (
      url: row['feed_url'] as String,
      etag: row['etag'] as String?,
      lastModified: row['last_modified'] as String?,
      failures: old,
      backoff: backoff,
    );
  });

  Future<List<CatalogueRow>> _identities(int id) => _db.query(
    'local_episodes',
    columns: [
      'id',
      'guid',
      'title',
      'published_at',
      'enclosure_url',
      'estimated_publication',
      'removed_from_feed',
      'fingerprint',
    ],
    where: 'podcast_id = ?',
    whereArgs: [id],
    orderBy: 'removed_from_feed, id',
  );

  Future<List<String>> _ambiguous(int id) async {
    final rows = await _db.query(
      'local_ambiguous_guids',
      columns: ['guid_hash'],
      where: 'podcast_id = ?',
      whereArgs: [id],
    );
    return rows.map((r) => r['guid_hash'] as String).toList();
  }

  Future<FeedMatches> _match(
    int? id,
    List<CatalogueRow> existing,
    List<FeedEpisode> incoming,
  ) async {
    final ambiguous = id == null ? const <String>[] : await _ambiguous(id);
    final addresses = _newAddresses(existing, incoming);
    return const FeedLibrary().match(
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
    );
  }

  // A copied episode may lack a GUID and have a rotating enclosure URL.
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
          (e.title, e.publishedAt): e.enclosureUrl,
    };
    return {
      for (final row in copied)
        if (!now.contains(row['enclosure_url']))
          row['id']: ?added.remove((row['title'], row['published_at'])),
    };
  }

  Future<({Podcast podcast, bool added})> save({
    int? podcastId,
    required String original,
    required FeedResponse response,
    required DateTime now,
    required DateTime next,
  }) async {
    final doc = response.document;
    final existing = podcastId == null || doc == null
        ? const <CatalogueRow>[]
        : await _identities(podcastId);
    final matches = doc == null
        ? null
        : await _match(podcastId, existing, doc.episodes);
    return _write((txn) async {
      final url = response.url;
      final owner = await _owner(txn, url);
      final int id;
      if (podcastId == null) {
        final known = await _owner(txn, original) ?? owner;
        id = known ?? await txn.insert('local_podcasts', {'feed_url': url});
        for (final address in {original, url}) {
          await txn.insert('local_feed_aliases', {
            'url': address,
            'podcast_id': id,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        if (known != null) {
          await txn.update(
            'local_podcasts',
            {'subscribed': 1},
            where: 'id = ?',
            whereArgs: [id],
          );
          return (podcast: await _podcast(txn, id), added: false);
        }
      } else {
        id = podcastId;
        if (owner == null) {
          await txn.insert('local_feed_aliases', {
            'url': url,
            'podcast_id': id,
          });
        } else if (owner != id) {
          throw const FeedLibraryException(
            FeedErrorKind.feed,
            'feed redirects to another known podcast',
          );
        }
      }
      await txn.update(
        'local_podcasts',
        {
          'feed_url': url,
          'etag': response.etag,
          'last_modified': response.lastModified,
          'last_success_at': now.millisecondsSinceEpoch,
          'last_error': null,
          'failures': 0,
          'next_refresh_at': next.millisecondsSinceEpoch,
          if (doc != null) ...{
            'title': doc.title,
            'author': doc.author,
            'description': doc.description,
            'image_url': doc.imageUrl,
            'link': doc.link,
          },
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      if (doc != null) {
        await _saveEpisodes(txn, id, doc.episodes, matches!, existing);
      }
      return (podcast: await _podcast(txn, id), added: podcastId == null);
    });
  }

  Future<void> _saveEpisodes(
    Transaction txn,
    int id,
    List<FeedEpisode> incoming,
    FeedMatches matches,
    List<CatalogueRow> existing,
  ) async {
    final previous = {for (final row in existing) row['id'] as int: row};
    final order = <int>[];
    final inserted = <int, int>{};
    var batch = txn.batch();
    var size = 0;
    var changed = false;

    Future<void> flush() async {
      final results = await batch.commit(noResult: inserted.isEmpty);
      for (final entry in inserted.entries) {
        order[entry.value] = results[entry.key] as int;
      }
      inserted.clear();
      batch = txn.batch();
      size = 0;
    }

    for (final hash in matches.ambiguous) {
      batch.insert('local_ambiguous_guids', {
        'podcast_id': id,
        'guid_hash': hash,
      });
      if (batch.length >= 128) await flush();
    }
    for (final match in matches.episodes) {
      final e = incoming[match.index];
      final estimate = match.estimatedPublication;
      final old = previous.remove(match.id);
      order.add(match.id ?? 0);
      if (old != null &&
          old['fingerprint'] == e.fingerprint &&
          old['guid'] == match.guid &&
          old['estimated_publication'] == estimate &&
          old['removed_from_feed'] == 0) {
        continue;
      }
      changed = true;
      final fields = {
        'podcast_id': id,
        'guid': match.guid,
        'title': e.title,
        'published_at': e.publishedAt,
        'duration_s': e.durationS,
        'enclosure_url': e.enclosureUrl,
        'enclosure_type': e.enclosureType,
        'enclosure_length': e.enclosureLength,
        'link': e.link,
        'image_url': e.imageUrl,
        'description': e.description,
        'search_title': e.searchTitle,
        'search_description': e.searchDescription,
        'estimated_publication': estimate,
        'removed_from_feed': 0,
        'fingerprint': e.fingerprint,
      };
      if (match.id == null) {
        inserted[batch.length] = order.length - 1;
        batch.insert('local_episodes', fields);
      } else {
        batch.update(
          'local_episodes',
          fields,
          where: 'id = ?',
          whereArgs: [match.id],
        );
      }
      for (final value in fields.values) {
        if (value is String) size += value.length;
      }
      if (batch.length >= 128 || size >= 128 * 1024) await flush();
    }
    for (final entry in previous.entries) {
      if (entry.value['removed_from_feed'] == 1) continue;
      changed = true;
      batch.update(
        'local_episodes',
        {'removed_from_feed': 1},
        where: 'id = ?',
        whereArgs: [entry.key],
      );
      if (batch.length >= 128) await flush();
    }
    if (batch.length > 0) await flush();
    final encoded = jsonEncode(order);
    await txn.rawUpdate(
      '''
      UPDATE local_podcasts SET feed_episode_order = ?, episodes_version = episodes_version + 1
      WHERE id = ? AND (? OR feed_episode_order IS NOT ?)''',
      [encoded, id, changed ? 1 : 0, encoded],
    );
  }
}

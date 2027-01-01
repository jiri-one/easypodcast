import 'dart:async';
import 'dart:convert';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../core/models.dart';

class EpisodeListInfo {
  const EpisodeListInfo(this.version, this.etag);

  final String version;
  final String? etag;
}

class LocalSnapshot {
  LocalSnapshot({
    required this.podcasts,
    required this.episodes,
    required this.states,
    required this.pendingStates,
    required this.clockRejections,
    required this.queue,
    required this.queuePending,
    required this.episodeLists,
  });

  final List<Podcast> podcasts;

  /// In server order (newest first) within each podcast.
  final List<Episode> episodes;
  final List<EpisodeState> states;
  final Set<int> pendingStates;
  final Map<int?, DateTime> clockRejections;
  final QueueState? queue;
  final bool queuePending;
  final Map<int, EpisodeListInfo> episodeLists;
}

abstract final class MetaKey {
  static const localMode = 'local_mode';
  static const token = 'token';
  static const serverUrl = 'server_url';
  static const serverId = 'server_id';
  static const deviceName = 'device_name';
  static const podcastsEtag = 'podcasts_etag';
  // With the validator of an older app, a 304 would hide the watch it did not save.
  static const stateEtag = 'state_etag_2';
  static const watch = 'watch';
  static const lastSync = 'last_sync';
}

class LocalStore {
  LocalStore(this.db);

  final Database db;
  final Map<String, String> _meta = {};

  static const schemaVersion = 6;
  static const _episodesTable = '''CREATE TABLE IF NOT EXISTS episodes (
    id INTEGER PRIMARY KEY, podcast_id INTEGER NOT NULL, sort INTEGER NOT NULL,
    title TEXT NOT NULL, enclosure_url TEXT NOT NULL, published_at INTEGER,
    duration_s INTEGER, enclosure_length INTEGER, image_url TEXT,
    removed_from_feed INTEGER NOT NULL)''';
  static const _episodesIndex =
      'CREATE INDEX IF NOT EXISTS episodes_podcast ON episodes (podcast_id, sort)';

  static Future<Database> open(
    DatabaseFactory factory,
    String path, {
    bool wal = false,
  }) => factory.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: schemaVersion,
      onConfigure: (db) async {
        // The isolate of a destroyed engine can hold its lock a little longer.
        await db.rawQuery('PRAGMA busy_timeout = 5000');
        if (!wal) return;
        await db.rawQuery('PRAGMA journal_mode = WAL');
        // A whole-library restore would otherwise keep its WAL until exit.
        await db.rawQuery('PRAGMA journal_size_limit = ${4 * 1024 * 1024}');
      },
      onCreate: (db, _) async {
        await createSchema(db);
        await _createCatalogue(db);
      },
      onUpgrade: (db, oldVersion, _) async {
        if (oldVersion < 2) {
          await db.execute(
            'ALTER TABLE episode_states ADD COLUMN duration_ms INTEGER',
          );
        }
        if (oldVersion < 3) {
          await db.execute(
            'ALTER TABLE descriptions ADD COLUMN episodes_version TEXT',
          );
          for (final table in ['episode_states', 'queue']) {
            await db.execute(
              'ALTER TABLE $table ADD COLUMN clock_rejected INTEGER NOT NULL DEFAULT 0',
            );
          }
        }
        if (oldVersion < 4) {
          await db.execute('ALTER TABLE episodes RENAME TO episodes_v3');
          await db.execute(_episodesTable);
          await db.execute(
            'INSERT INTO episodes SELECT id, podcast_id, sort, title, enclosure_url, '
            'published_at, duration_s, enclosure_length, image_url, removed_from_feed FROM episodes_v3',
          );
          await db.execute('DROP TABLE episodes_v3');
          await db.execute(_episodesIndex);
          await db.delete('meta', where: "key = 'device_id'");
        }
        if (oldVersion < 5) {
          await db.execute(
            'ALTER TABLE podcasts ADD COLUMN show_in_new_episodes INTEGER NOT NULL DEFAULT 1',
          );
          // The saved list predates the column.
          await db.delete('meta', where: "key = 'podcasts_etag'");
        }
        if (oldVersion < 6) await _createCatalogue(db);
      },
      onDowngrade: onDatabaseVersionChangeError,
    ),
  );

  static Future<void> _createCatalogue(Database db) async {
    await db.delete('episode_lists');
    await db.delete('meta', where: "key IN ('podcasts_etag', 'state_etag')");
    // An older app lowers the file's version but leaves these tables in it.
    final tables = await db.query(
      'sqlite_master',
      where: "name = 'local_podcasts'",
    );
    if (tables.isNotEmpty) return;
    final batch = db.batch()
      ..execute("ALTER TABLE episodes ADD COLUMN guid TEXT NOT NULL DEFAULT ''")
      ..execute('''CREATE TABLE local_podcasts (
        id INTEGER PRIMARY KEY AUTOINCREMENT, feed_url TEXT NOT NULL,
        title TEXT NOT NULL DEFAULT '', author TEXT NOT NULL DEFAULT '',
        description TEXT NOT NULL DEFAULT '', image_url TEXT, link TEXT,
        subscribed INTEGER NOT NULL DEFAULT 1, show_in_new_episodes INTEGER NOT NULL DEFAULT 1,
        etag TEXT, last_modified TEXT, body_hash TEXT NOT NULL DEFAULT '',
        last_success_at INTEGER, last_error TEXT,
        failures INTEGER NOT NULL DEFAULT 0, next_refresh_at INTEGER NOT NULL DEFAULT 0,
        feed_episode_order TEXT, episodes_version INTEGER NOT NULL DEFAULT 0)''')
      ..execute('''CREATE TABLE local_feed_aliases (
        url TEXT PRIMARY KEY, podcast_id INTEGER NOT NULL)''')
      // Long texts come last, so that lists do not read their overflow pages.
      ..execute(
        '''CREATE TABLE local_episodes (
        id INTEGER PRIMARY KEY AUTOINCREMENT, podcast_id INTEGER NOT NULL,
        removed_from_feed INTEGER NOT NULL, published_at INTEGER, estimated_publication INTEGER,
        duration_s INTEGER, enclosure_length INTEGER, fingerprint TEXT NOT NULL, guid TEXT NOT NULL,
        enclosure_url TEXT NOT NULL, enclosure_type TEXT, link TEXT, image_url TEXT, title TEXT NOT NULL,
        search_title TEXT NOT NULL, search_description TEXT NOT NULL, description TEXT NOT NULL)''',
      )
      ..execute(
        'CREATE INDEX local_episodes_podcast ON local_episodes (podcast_id, removed_from_feed, id)',
      )
      ..execute(
        '''CREATE TABLE local_ambiguous_guids (
        podcast_id INTEGER NOT NULL, guid_hash TEXT NOT NULL, PRIMARY KEY (podcast_id, guid_hash))''',
      );
    // Keep stale device writes outside the server's ID range.
    for (final name in ['local_podcasts', 'local_episodes']) {
      batch.insert('sqlite_sequence', {'name': name, 'seq': 1 << 40});
    }
    await batch.commit(noResult: true);
  }

  static Future<void> createSchema(Database db) async {
    final batch = db.batch()
      ..execute('''CREATE TABLE IF NOT EXISTS podcasts (
        id INTEGER PRIMARY KEY, feed_url TEXT NOT NULL, title TEXT NOT NULL,
        author TEXT NOT NULL, description TEXT NOT NULL, image_url TEXT, link TEXT,
        subscribed INTEGER NOT NULL, episode_count INTEGER NOT NULL,
        played_count INTEGER NOT NULL, episodes_version TEXT NOT NULL,
        last_success_at INTEGER, last_error TEXT,
        show_in_new_episodes INTEGER NOT NULL DEFAULT 1)''')
      ..execute(_episodesTable)
      ..execute(_episodesIndex)
      ..execute('''CREATE TABLE IF NOT EXISTS episode_states (
        episode_id INTEGER PRIMARY KEY, position_ms INTEGER NOT NULL,
        status TEXT NOT NULL, duration_ms INTEGER, updated_at INTEGER NOT NULL,
        pending INTEGER NOT NULL, clock_rejected INTEGER NOT NULL DEFAULT 0)''')
      ..execute('''CREATE TABLE IF NOT EXISTS queue (
        id INTEGER PRIMARY KEY CHECK (id = 1), episode_ids TEXT NOT NULL,
        updated_at INTEGER NOT NULL, pending INTEGER NOT NULL,
        clock_rejected INTEGER NOT NULL DEFAULT 0)''')
      ..execute(
        '''CREATE TABLE IF NOT EXISTS descriptions (
        episode_id INTEGER PRIMARY KEY, text TEXT NOT NULL, episodes_version TEXT)''',
      )
      ..execute(
        '''CREATE TABLE IF NOT EXISTS episode_lists (
        podcast_id INTEGER PRIMARY KEY, episodes_version TEXT NOT NULL, etag TEXT)''',
      )
      ..execute(
        'CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
      );
    await batch.commit(noResult: true);
  }

  Future<LocalSnapshot> load() async {
    final metaRows = await db.query('meta');

    _meta
      ..clear()
      ..addAll({
        for (final row in metaRows)
          row['key'] as String: row['value'] as String,
      });
    return readSnapshot(db);
  }

  static List<int> queuedIds(Map<String, Object?> row) =>
      List<int>.from(jsonDecode(row['episode_ids'] as String) as List);

  static Future<LocalSnapshot> readSnapshot(DatabaseExecutor db) async {
    final podcastRows = await db.query('podcasts');
    final episodeRows = await db.rawQuery('''
      SELECT $episodeColumns FROM episodes ORDER BY podcast_id, sort''');
    final stateRows = await db.query('episode_states');
    final queueRows = await db.query('queue');
    final listRows = await db.query('episode_lists');
    final pending = <int>{};
    final clockRejections = <int?, DateTime>{};
    final states = <EpisodeState>[];
    for (final row in stateRows) {
      final id = row['episode_id'] as int;
      final updatedAt = utcFromMs(row['updated_at'] as int);
      states.add(
        EpisodeState(
          episodeId: id,
          positionMs: row['position_ms'] as int,
          status: EpisodeStatus.fromJson(row['status'] as String),
          durationMs: row['duration_ms'] as int?,
          updatedAt: updatedAt,
        ),
      );
      if (row['pending'] == 1) {
        pending.add(id);
        if (row['clock_rejected'] == 1) clockRejections[id] = updatedAt;
      }
    }
    final queueRow = queueRows.isEmpty ? null : queueRows.first;
    if (queueRow != null &&
        queueRow['pending'] == 1 &&
        queueRow['clock_rejected'] == 1) {
      clockRejections[null] = utcFromMs(queueRow['updated_at'] as int);
    }
    return LocalSnapshot(
      podcasts: [for (final row in podcastRows) podcastFromRow(row)],
      episodes: [for (final row in episodeRows) episodeFromRow(row)],
      states: states,
      pendingStates: pending,
      clockRejections: clockRejections,
      queue: queueRow == null
          ? null
          : QueueState(
              episodeIds: queuedIds(queueRow),
              updatedAt: utcFromMs(queueRow['updated_at'] as int),
            ),
      queuePending: queueRow?['pending'] == 1,
      episodeLists: {
        for (final row in listRows)
          row['podcast_id'] as int: EpisodeListInfo(
            row['episodes_version'] as String,
            row['etag'] as String?,
          ),
      },
    );
  }

  String? meta(String key) => _meta[key];

  WatchEpisodes? get watch {
    final value = _meta[MetaKey.watch];
    if (value == null || _meta[MetaKey.token] == null) return null;
    return WatchEpisodes.fromJson(jsonDecode(value) as Map<String, Object?>);
  }

  Future<void> setWatch(WatchEpisodes? value) async {
    // A pick can change the cached state without a new validator.
    await Future.wait([
      setMeta(MetaKey.stateEtag, null),
      setMeta(MetaKey.watch, value == null ? null : jsonEncode(value)),
    ]);
  }

  Future<void> setMeta(String key, String? value) async {
    if (value == null) {
      _meta.remove(key);
      await db.delete('meta', where: 'key = ?', whereArgs: [key]);
    } else {
      _meta[key] = value;
      await db.insert('meta', {
        'key': key,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
  }

  Future<void> replacePodcasts(
    List<Podcast> podcasts,
    Set<int> removed, {
    Transaction? transaction,
  }) async {
    final batch = (transaction ?? db).batch();
    if (removed.isNotEmpty) {
      final ids = removed.join(',');
      batch
        ..delete('podcasts', where: 'id IN ($ids)')
        ..delete('episodes', where: 'podcast_id IN ($ids)')
        ..delete('episode_lists', where: 'podcast_id IN ($ids)');
    }
    for (final p in podcasts) {
      batch.insert(
        'podcasts',
        podcastRow(p),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  Future<void> upsertPodcast(Podcast podcast) async {
    // With the old list version kept, a list restored by another device would answer 304.
    _meta.remove(MetaKey.podcastsEtag);
    final batch = db.batch()
      ..delete('meta', where: 'key = ?', whereArgs: [MetaKey.podcastsEtag])
      ..insert(
        'podcasts',
        podcastRow(podcast),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    await batch.commit(noResult: true);
  }

  Future<LocalSnapshot> installCopy(
    Transaction txn,
    List<Podcast> podcasts,
    FutureOr<List<Episode>> Function(Podcast) episodes,
  ) async {
    await replacePodcasts(podcasts, {}, transaction: txn);
    for (final p in podcasts) {
      await writeEpisodes(
        txn,
        p.id,
        await episodes(p),
        EpisodeListInfo(p.episodesVersion, null),
      );
    }
    return readSnapshot(txn);
  }

  Future<void> replaceEpisodes(
    int podcastId,
    List<Episode> episodes,
    EpisodeListInfo info,
  ) => db.transaction((txn) => writeEpisodes(txn, podcastId, episodes, info));

  static Future<void> writeEpisodes(
    Transaction txn,
    int podcastId,
    List<Episode> episodes,
    EpisodeListInfo info,
  ) async {
    var batch = txn.batch()
      ..delete(
        'episodes',
        where: 'podcast_id = ? AND id NOT IN (SELECT value FROM json_each(?))',
        whereArgs: [
          podcastId,
          jsonEncode([for (final e in episodes) e.id]),
        ],
      );
    for (var start = 0; start < episodes.length; start += 256) {
      final part = episodes.skip(start).take(256);
      final values = List.filled(
        part.length,
        '(?,?,?,?,?,?,?,?,?,?,?)',
      ).join(',');
      batch.execute(
        '''
        INSERT INTO episodes ($_storedColumns) VALUES $values
        ON CONFLICT(id) DO UPDATE SET ($_storedColumns) = ($_incomingColumns)
        WHERE ($_storedColumns) IS NOT ($_incomingColumns)''',
        [
          for (final (i, e) in part.indexed) ...[
            e.id,
            e.podcastId,
            e.title,
            e.enclosureUrl,
            e.publishedAt?.millisecondsSinceEpoch,
            e.durationS,
            e.enclosureLength,
            e.imageUrl,
            e.removedFromFeed ? 1 : 0,
            // Prepending episodes leaves the older rows in place.
            start + i - episodes.length,
            e.guid,
          ],
        ],
      );
      if (batch.length >= 4) {
        await batch.commit(noResult: true);
        batch = txn.batch();
      }
    }
    batch.insert('episode_lists', {
      'podcast_id': podcastId,
      'episodes_version': info.version,
      'etag': info.etag,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await batch.commit(noResult: true);
  }

  Future<void> setEpisodeListInfo(int podcastId, EpisodeListInfo info) =>
      db.insert('episode_lists', {
        'podcast_id': podcastId,
        'episodes_version': info.version,
        'etag': info.etag,
      }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<void> writeStates(
    Iterable<EpisodeState> states, {
    QueueState? queue,
    Set<int?> pending = const {},
    Map<int?, DateTime> clockRejections = const {},
    DateTime? lastSync,
    Transaction? transaction,
  }) async {
    var batch = (transaction ?? db).batch();
    void write(String table, Map<String, Object?> row, int? id, DateTime at) {
      batch.insert(table, {
        ...row,
        'updated_at': at.millisecondsSinceEpoch,
        'pending': pending.contains(id) ? 1 : 0,
        'clock_rejected': clockRejections[id] == at ? 1 : 0,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }

    for (final state in states) {
      write(
        'episode_states',
        {
          'episode_id': state.episodeId,
          'position_ms': state.positionMs,
          'status': state.status.json,
          'duration_ms': state.durationMs,
        },
        state.episodeId,
        state.updatedAt,
      );
      if (transaction != null && batch.length >= 256) {
        await batch.commit(noResult: true);
        batch = transaction.batch();
      }
    }
    if (queue != null) {
      write(
        'queue',
        {'id': 1, 'episode_ids': jsonEncode(queue.episodeIds)},
        null,
        queue.updatedAt,
      );
    }
    if (lastSync != null) {
      batch.insert('meta', {
        'key': MetaKey.lastSync,
        'value': formatTime(lastSync),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
    if (lastSync != null) _meta[MetaKey.lastSync] = formatTime(lastSync);
  }

  Future<({String text, String? version})?> description(int episodeId) async {
    final rows = await db.query(
      'descriptions',
      where: 'episode_id = ?',
      whereArgs: [episodeId],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    return (
      text: row['text'] as String,
      version: row['episodes_version'] as String?,
    );
  }

  Future<void> setDescription(
    int episodeId,
    String text,
    String? version, {
    required bool replace,
  }) => db.insert(
    'descriptions',
    {'episode_id': episodeId, 'text': text, 'episodes_version': version},
    conflictAlgorithm: replace
        ? ConflictAlgorithm.replace
        : ConflictAlgorithm.ignore,
  );

  Future<void> clearLibrary(String serverId, {bool local = false}) =>
      installLibrary(serverId, local: local, populate: (_) async {});

  Future<T> installLibrary<T>(
    String serverId, {
    required bool local,
    required Future<T> Function(Transaction) populate,
    bool keepCopy = false,
    Future<void> Function(Transaction)? verify,
    Map<String, String> login = const {},
  }) async {
    final meta = <String, String?>{
      MetaKey.podcastsEtag: null,
      MetaKey.stateEtag: null,
      MetaKey.watch: null,
      MetaKey.lastSync: null,
      MetaKey.localMode: local ? '1' : null,
      MetaKey.serverId: serverId,
      if (local) MetaKey.token: null,
      ...login,
    };
    final result = await db.transaction((txn) async {
      await verify?.call(txn);
      final batch = txn.batch();
      for (final table in [
        if (!keepCopy) ...[
          'podcasts',
          'episodes',
          'episode_states',
          'queue',
          'episode_lists',
        ],
        'local_podcasts',
        'local_episodes',
        'local_feed_aliases',
        'local_ambiguous_guids',
      ]) {
        batch.delete(table);
      }
      for (final entry in meta.entries) {
        if (entry.value == null) {
          batch.delete('meta', where: 'key = ?', whereArgs: [entry.key]);
        } else {
          batch.insert('meta', {
            'key': entry.key,
            'value': entry.value,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
      await batch.commit(noResult: true);
      final value = await populate(txn);
      await txn.delete('descriptions');
      return value;
    });
    for (final entry in meta.entries) {
      final value = entry.value;
      if (value == null) {
        _meta.remove(entry.key);
      } else {
        _meta[entry.key] = value;
      }
    }
    return result;
  }

  static DateTime? _fromMsOrNull(Object? ms) =>
      ms == null ? null : utcFromMs(ms as int);

  static Podcast podcastFromRow(Map<String, Object?> row) => Podcast(
    id: row['id'] as int,
    feedUrl: row['feed_url'] as String,
    title: row['title'] as String,
    author: row['author'] as String,
    description: row['description'] as String,
    imageUrl: row['image_url'] as String?,
    link: row['link'] as String?,
    subscribed: row['subscribed'] == 1,
    showInNewEpisodes: row['show_in_new_episodes'] == 1,
    episodeCount: row['episode_count'] as int,
    playedCount: row['played_count'] as int,
    episodesVersion: row['episodes_version'] as String,
    lastSuccessAt: _fromMsOrNull(row['last_success_at']),
    lastError: row['last_error'] as String?,
  );

  static Map<String, Object?> podcastRow(Podcast p) => {
    'id': p.id,
    'feed_url': p.feedUrl,
    'title': p.title,
    'author': p.author,
    'description': p.description,
    'image_url': p.imageUrl,
    'link': p.link,
    'subscribed': p.subscribed ? 1 : 0,
    'show_in_new_episodes': p.showInNewEpisodes ? 1 : 0,
    'episode_count': p.episodeCount,
    'played_count': p.playedCount,
    'episodes_version': p.episodesVersion,
    'last_success_at': p.lastSuccessAt?.millisecondsSinceEpoch,
    'last_error': p.lastError,
  };

  static const episodeColumns = '''
    id, podcast_id, title, enclosure_url, published_at, duration_s,
    enclosure_length, image_url, removed_from_feed''';

  static Episode episodeFromRow(Map<String, Object?> row) => Episode(
    id: row['id'] as int,
    podcastId: row['podcast_id'] as int,
    title: row['title'] as String,
    enclosureUrl: row['enclosure_url'] as String,
    publishedAt: _fromMsOrNull(row['published_at']),
    durationS: row['duration_s'] as int?,
    enclosureLength: row['enclosure_length'] as int?,
    imageUrl: row['image_url'] as String?,
    removedFromFeed: row['removed_from_feed'] == 1,
  );

  static const _storedColumns = '$episodeColumns, sort, guid';
  static final _incomingColumns = _storedColumns
      .split(',')
      .map((column) => 'excluded.${column.trim()}')
      .join(', ');
}

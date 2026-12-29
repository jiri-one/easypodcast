import 'dart:convert';

import 'feed_library.dart';
import 'local_store.dart';

Future<void> keepServerCopy(LocalStore store, String libraryId) async {
  const feeds = FeedLibrary();
  final orders = <int, String>{};
  final search =
      <({int id, String title, String description, int? estimate})>[];
  final podcasts = await store.db.query('podcasts', columns: ['id']);
  for (final podcast in podcasts) {
    final id = podcast['id'] as int;
    final rows = await store.db.query(
      'episodes',
      columns: ['id', 'guid', 'enclosure_url', 'published_at', 'sort'],
      where: 'podcast_id = ?',
      whereArgs: [id],
      orderBy: 'sort',
    );
    orders[id] = jsonEncode([for (final row in rows) row['id']]);
    final estimates = <int, int?>{};
    if (rows.any((row) => row['published_at'] == null)) {
      final matches = await feeds.match(
        existing: const [],
        ambiguous: const [],
        incoming: [
          for (final row in rows)
            (
              guid: row['guid'] as String,
              enclosureUrl: row['enclosure_url'] as String,
              publishedAt: row['published_at'] as int?,
            ),
        ],
      );
      for (final match in matches.episodes) {
        estimates[match.index] = match.estimatedPublication;
      }
    }
    for (var start = 0; start < rows.length; start += 128) {
      final part = await store.db.rawQuery(
        '''
        SELECT e.id, e.title, d.text FROM episodes e
        LEFT JOIN descriptions d ON d.episode_id = e.id
        WHERE e.podcast_id = ? AND e.sort >= ? ORDER BY e.sort LIMIT 128''',
        [id, rows[start]['sort']],
      );
      final texts = await feeds.normalizeTexts([
        for (final row in part) ...[
          row['title'] as String,
          row['text'] as String? ?? '',
        ],
      ]);
      for (final (i, row) in part.indexed) {
        search.add((
          id: row['id'] as int,
          title: texts[2 * i],
          description: texts[2 * i + 1],
          estimate: estimates[start + i],
        ));
      }
    }
  }

  await store.installLibrary(
    libraryId,
    local: true,
    keepCopy: true,
    populate: (txn) async {
      await txn.execute('''
      INSERT INTO local_podcasts (id, feed_url, title, author, description, image_url, link,
        subscribed, show_in_new_episodes, last_success_at)
      SELECT id, feed_url, title, author, description, image_url, link,
        subscribed, show_in_new_episodes, last_success_at FROM podcasts''');
      await txn.execute(
        'INSERT INTO local_feed_aliases SELECT feed_url, id FROM podcasts',
      );
      await txn.update('episode_lists', {
        'episodes_version': '0',
        'etag': null,
      });
      var batch = txn.batch();
      for (final entry in orders.entries) {
        batch.update(
          'local_podcasts',
          {'feed_episode_order': entry.value},
          where: 'id = ?',
          whereArgs: [entry.key],
        );
        if (batch.length >= 128) {
          await batch.commit(noResult: true);
          batch = txn.batch();
        }
      }
      await batch.commit(noResult: true);
      var start = 0;
      while (start < search.length) {
        var end = start;
        var size = 0;
        while (end < search.length && end - start < 128 && size < 128 * 1024) {
          final e = search[end++];
          size += e.title.length + e.description.length;
        }
        final values = List.filled(end - start, '(?, ?, ?, ?)').join(',');
        await txn.rawInsert(
          '''
          INSERT INTO local_episodes (id, podcast_id, guid, title, published_at, duration_s,
            enclosure_url, enclosure_length, image_url, removed_from_feed, fingerprint,
            description, search_title, search_description, estimated_publication)
          WITH input(id, title, description, estimate) AS (VALUES $values)
          SELECT e.id, e.podcast_id, e.guid, e.title, e.published_at, e.duration_s,
            e.enclosure_url, e.enclosure_length, e.image_url, e.removed_from_feed, '',
            coalesce(d.text, ''), input.title, input.description, input.estimate
          FROM input JOIN episodes e ON e.id = input.id
          LEFT JOIN descriptions d ON d.episode_id = e.id''',
          [
            for (final e in search.getRange(start, end)) ...[
              e.id,
              e.title,
              e.description,
              e.estimate,
            ],
          ],
        );
        start = end;
      }
      await txn.delete(
        'episode_states',
        where: 'episode_id NOT IN (SELECT id FROM episodes)',
      );
      final queue = await txn.query('queue', columns: ['episode_ids']);
      if (queue.isNotEmpty) {
        final ids = LocalStore.queuedIds(queue.single);
        final known = {for (final e in search) e.id};
        await txn.update('queue', {
          'episode_ids': jsonEncode(ids.where(known.contains).toList()),
        });
      }
    },
  );
}

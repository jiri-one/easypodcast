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
      columns: ['id', 'guid', 'enclosure_url', 'published_at'],
      where: 'podcast_id = ?',
      whereArgs: [id],
      orderBy: 'sort',
    );
    orders[id] = jsonEncode([for (final row in rows) row['id']]);
    final matches = await feeds.match(
      existing: const [],
      ambiguous: const [],
      incoming: [
        for (final row in rows)
          (
            guid: row['guid'] as String,
            enclosureUrl: row['enclosure_url'] as String,
            publishedAt: row['published_at'] == null
                ? null
                : DateTime.fromMillisecondsSinceEpoch(
                    row['published_at'] as int,
                    isUtc: true,
                  ),
          ),
      ],
    );
    final estimates = {
      for (final match in matches.episodes)
        match.index: match.estimatedPublication?.millisecondsSinceEpoch,
    };
    for (var start = 0; start < rows.length; start += 128) {
      final part = await store.db.rawQuery(
        '''
        SELECT e.id, e.title, d.text FROM episodes e
        LEFT JOIN descriptions d ON d.episode_id = e.id
        WHERE e.podcast_id = ? ORDER BY e.sort LIMIT 128 OFFSET ?''',
        [id, start],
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
      var size = 0;
      for (final e in search) {
        batch.rawInsert(
          '''
        INSERT INTO local_episodes (id, podcast_id, guid, title, published_at, duration_s,
          enclosure_url, enclosure_length, image_url, removed_from_feed, fingerprint,
          description, search_title, search_description, estimated_publication)
        SELECT e.id, e.podcast_id, e.guid, e.title, e.published_at, e.duration_s,
          e.enclosure_url, e.enclosure_length, e.image_url, e.removed_from_feed, '',
          coalesce(d.text, ''), ?, ?, ? FROM episodes e
        LEFT JOIN descriptions d ON d.episode_id = e.id WHERE e.id = ?''',
          [e.title, e.description, e.estimate, e.id],
        );
        size += e.title.length + e.description.length;
        if (batch.length >= 128 || size >= 128 * 1024) {
          await batch.commit(noResult: true);
          batch = txn.batch();
          size = 0;
        }
      }
      await batch.commit(noResult: true);
      await txn.delete(
        'episode_states',
        where: 'episode_id NOT IN (SELECT id FROM episodes)',
      );
      final queue = await txn.query('queue', columns: ['episode_ids']);
      if (queue.isNotEmpty) {
        final ids = jsonDecode(queue.single['episode_ids'] as String) as List;
        final known = {for (final e in search) e.id};
        await txn.update('queue', {
          'episode_ids': jsonEncode(ids.where(known.contains).toList()),
        });
      }
    },
  );
}

import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../core/models.dart';
import '../core/sync.dart';

typedef PodcastPart = ({Uint8List bytes, List<int> ids});

Future<List<Uint8List>> _encodeEpisodes(
  List<Map<String, Object?>> rows,
  List<int?> positions,
  bool withIds,
) => Isolate.run(() {
  String? time(Object? ms) => ms == null
      ? null
      : formatTime(DateTime.fromMillisecondsSinceEpoch(ms as int, isUtc: true));
  return [
    for (final (i, row) in rows.indexed)
      utf8.encode(
        jsonEncode({
          if (withIds) 'id': row['id'],
          'guid': row['guid'],
          'title': row['title'],
          'published_at': time(row['published_at']),
          'estimated_publication': time(row['estimated_publication']),
          'duration_s': row['duration_s'],
          'enclosure_url': row['enclosure_url'],
          'enclosure_type': row['enclosure_type'],
          'enclosure_length': row['enclosure_length'],
          'link': row['link'],
          'image_url': row['image_url'],
          'description': row['description'],
          'removed_from_feed': row['removed_from_feed'] == 1,
          'feed_order': positions[i],
        }),
      ),
  ];
});

Future<(Uint8List, Map<int, int>)> _header(
  Podcast p,
  List<Map<String, Object?>> aliases,
  List<Map<String, Object?>> hashes,
  String? orderJson,
  List<Map<String, Object?>> archived,
) => Isolate.run(() {
  final order = jsonDecode(orderJson ?? '[]') as List;
  final removedIds = {for (final row in archived) row['id']};
  final live = order.where((id) => !removedIds.contains(id));
  final positions = {for (final (i, id) in live.indexed) id as int: i};
  final header = jsonEncode({
    'feed_url': p.feedUrl,
    'aliases': [for (final row in aliases) row['url']],
    'title': p.title,
    'author': p.author,
    'description': p.description,
    'image_url': p.imageUrl,
    'link': p.link,
    'subscribed': p.subscribed,
    'show_in_new_episodes': p.showInNewEpisodes,
    'ambiguous_guids': [for (final row in hashes) row['guid_hash']],
  });
  final prefix = utf8.encode(
    '${header.substring(0, header.length - 1)},"episodes":[',
  );
  return (prefix, positions);
});

Stream<PodcastPart> podcastDocuments(
  DatabaseExecutor db,
  Podcast p, {
  bool withIds = false,
}) async* {
  final aliases = await db.rawQuery(
    'SELECT url FROM local_feed_aliases WHERE podcast_id = ? AND url <> ? ORDER BY url',
    [p.id, p.feedUrl],
  );
  final hashes = await db.rawQuery(
    'SELECT guid_hash FROM local_ambiguous_guids WHERE podcast_id = ? ORDER BY guid_hash',
    [p.id],
  );
  final info = await db.rawQuery(
    'SELECT feed_episode_order FROM local_podcasts WHERE id = ?',
    [p.id],
  );
  // A disconnected copy can still have archived entries in its saved list order.
  final archived = await db.rawQuery(
    'SELECT id FROM local_episodes WHERE podcast_id = ? AND removed_from_feed = 1',
    [p.id],
  );
  final (prefix, positions) = await _header(
    p,
    aliases,
    hashes,
    info.single['feed_episode_order'] as String?,
    archived,
  );
  const suffix = [93, 125];
  const limit = 900 * 1024;
  if (prefix.length + suffix.length >= limit) {
    throw TransferFailed(title: p.title);
  }
  final body = BytesBuilder(copy: false)..add(prefix);
  var ids = <int>[];
  PodcastPart finish() {
    body.add(suffix);
    final part = (bytes: body.takeBytes(), ids: ids);
    ids = [];
    body.add(prefix);
    return part;
  }

  for (final removed in [0, 1]) {
    var last = 0;
    while (true) {
      final rows = await db.rawQuery(
        '''
        SELECT id, guid, title, published_at, estimated_publication, duration_s,
          enclosure_url, enclosure_type, enclosure_length, link, image_url,
          description, removed_from_feed FROM local_episodes
        WHERE podcast_id = ? AND removed_from_feed = ? AND id > ? ORDER BY id LIMIT 128''',
        [p.id, removed, last],
      );
      if (rows.isEmpty) break;
      // A concurrent refresh will be sent in the next pass.
      if (removed == 0 &&
          rows.any((row) => !positions.containsKey(row['id']))) {
        return;
      }
      final encoded = await _encodeEpisodes(rows, [
        for (final row in rows) removed == 1 ? null : positions[row['id']]!,
      ], withIds);
      for (final (i, bytes) in encoded.indexed) {
        if (prefix.length + bytes.length + suffix.length >= limit) {
          throw TransferFailed(title: p.title);
        }
        if (ids.isNotEmpty &&
            body.length + 1 + bytes.length + suffix.length >= limit) {
          yield finish();
        }
        if (ids.isNotEmpty) body.addByte(44);
        body.add(bytes);
        last = rows[i]['id'] as int;
        ids.add(last);
      }
      if (rows.length < 128) break;
    }
  }
  yield finish();
}

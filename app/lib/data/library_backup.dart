import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../core/models.dart';
import '../core/sync.dart';
import 'feed_library.dart';
import 'local_catalogue.dart';
import 'local_store.dart';
import 'podcast_documents.dart';

const _format = 'easypodcast-library';
const _lineLimit = 8 * 1024 * 1024;
typedef _Json = Map<String, dynamic>;
typedef BackupInfo = ({DateTime created, int count, int maxId});

void _check(bool ok) {
  if (!ok) throw const FormatException('Invalid library backup');
}

// A closure in _worker would also capture the database callback.
Future<T> _run<T>(Future<T> Function(SendPort) work, SendPort send) =>
    Isolate.run(() => work(send));

Future<T> _worker<T>(
  Future<T> Function(SendPort) work,
  Future<Object?> Function(Object?) database,
) async {
  final port = ReceivePort();
  port.listen((message) async {
    final (reply, value) = message as (SendPort, Object?);
    try {
      reply.send((true, await database(value)));
    } on Object {
      reply.send((false, null));
    }
  });
  try {
    return await _run(work, port.sendPort);
  } finally {
    port.close();
  }
}

Future<Object?> _exchange(SendPort db, Object? value) async {
  final response = ReceivePort();
  try {
    db.send((response.sendPort, value));
    final (ok, data) = (await response.first) as (bool, Object?);
    if (!ok) throw StateError('Library read or write failed');
    return data;
  } finally {
    response.close();
  }
}

Stream<Uint8List> _documents(Transaction txn, List<Podcast> podcasts) async* {
  for (final p in podcasts) {
    await for (final part in podcastDocuments(txn, p, withIds: true)) {
      yield part.bytes;
    }
  }
}

Future<Uint8List> writeBackup(
  LocalStore store,
  DateTime now,
  List<EpisodeState> states,
  QueueState? queue,
) => store.db.transaction((txn) async {
  final podcasts = await LocalCatalogue.listed(txn, includeHidden: true);
  final parts = StreamIterator(_documents(txn, podcasts));
  try {
    return await _compress(
      podcasts.length,
      now,
      states,
      queue,
      (_) async => await parts.moveNext() ? parts.current : null,
    );
  } finally {
    await parts.cancel();
  }
});

Future<Uint8List> _compress(
  int count,
  DateTime now,
  List<EpisodeState> states,
  QueueState? queue,
  Future<Object?> Function(Object?) database,
) => _worker((db) async {
  late Uint8List output;
  final sink = gzip.encoder.startChunkedConversion(
    ByteConversionSink.withCallback(
      (data) => output = Uint8List.fromList(data),
    ),
  );
  void line(Object value) {
    final bytes = utf8.encode(jsonEncode(value));
    _check(bytes.length <= _lineLimit);
    sink.add(bytes);
    sink.add([10]);
  }

  line({
    'format': _format,
    'version': 1,
    'created_at': formatTime(now),
    'podcasts': count,
  });
  final prefix = utf8.encode('{"podcast":');
  while (true) {
    final next = await _exchange(db, null);
    if (next == null) break;
    sink.add(prefix);
    sink.add(next as Uint8List);
    sink.add([125, 10]);
  }
  line({
    'state': {
      'episodes': [for (final state in states) state.toJson()],
      'queue': queue?.toJson(),
    },
  });
  sink.close();
  return output;
}, database);

Stream<_Json> _lines(Uint8List bytes) async* {
  _check(
    bytes.length >= 18 && bytes[0] == 31 && bytes[1] == 139 && bytes[2] == 8,
  );
  final input = Stream.fromIterable([
    for (var i = 0; i < bytes.length; i += 8192)
      Uint8List.sublistView(bytes, i, min(i + 8192, bytes.length)),
  ]);
  final line = BytesBuilder(copy: false);
  var size = 0;
  _Json decode() => jsonDecode(utf8.decode(line.takeBytes())) as _Json;
  await for (final chunk in gzip.decoder.bind(input)) {
    size += chunk.length;
    var start = 0;
    while (start < chunk.length) {
      final lf = chunk.indexOf(10, start);
      final end = lf < 0 ? chunk.length : lf;
      _check(line.length + end - start <= _lineLimit);
      line.add(chunk.sublist(start, end));
      if (lf >= 0) yield decode();
      start = end + 1;
    }
  }
  if (line.isNotEmpty) yield decode();
  _check(
    ByteData.sublistView(bytes).getUint32(bytes.length - 4, Endian.little) ==
        size % 0x100000000,
  );
}

void _url(Object? value) {
  final uri = Uri.parse(value as String);
  _check(
    (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty,
  );
}

DateTime _time(Object? value) {
  final time = DateTime.parse(value as String);
  _check(time.isUtc);
  return time;
}

void _fields(_Json row, List<String> strings) {
  for (final field in strings) {
    _check(row[field] is String);
  }
  for (final value in row.values.whereType<String>()) {
    _check(!value.contains('\x00'));
  }
  for (final field in ['image_url', 'link']) {
    _check(row[field] == null || row[field] is String);
  }
}

Future<BackupInfo> checkBackup(Uint8List bytes) async {
  try {
    return await Isolate.run(() => _scan(bytes, null));
  } on BackupTooNew {
    rethrow;
  } on Object {
    throw const FormatException('Invalid library backup');
  }
}

Future<BackupInfo> _scan(Uint8List bytes, SendPort? db) async {
  DateTime? created;
  var count = 0;
  var found = 0;
  var maxId = 0;
  var finished = false;
  final addresses = <String>{};
  final ids = <int>{};
  final positions = <int>{};
  String? previous;
  var episodes = 0;
  final hash = RegExp(r'^[0-9a-fA-F]{64}$');
  await for (final row in _lines(bytes)) {
    _check(!finished);
    if (created == null) {
      _check(row['format'] == _format);
      final version = row['version'] as int;
      if (version > 1) throw const BackupTooNew();
      _check(version == 1);
      created = _time(row['created_at']);
      count = row['podcasts'] as int;
      continue;
    }
    _check(row.length == 1);
    if (row['podcast'] case final _Json doc) {
      final items = doc.remove('episodes') as List;
      final metadata = jsonEncode(doc);
      if (previous != metadata) {
        previous = metadata;
        found++;
        positions.clear();
        episodes = 0;
        _fields(doc, ['feed_url', 'title', 'author', 'description']);
        _check(
          doc['subscribed'] is bool && doc['show_in_new_episodes'] is bool,
        );
        for (final url in [doc['feed_url'], ...doc['aliases'] as List]) {
          _url(url);
          _check(addresses.add(url as String));
        }
        final hashes = (doc['ambiguous_guids'] as List).cast<String>();
        _check(
          hashes.length <= 50000 &&
              hashes.toSet().length == hashes.length &&
              hashes.every(hash.hasMatch),
        );
      } else {
        _check(episodes > 0 && items.isNotEmpty);
      }
      episodes += items.length;
      _check(episodes <= 50000);
      for (final item in items.cast<_Json>()) {
        final id = item['id'] as int;
        _check(id > 0 && id < (1 << 62) && ids.add(id));
        maxId = max(maxId, id);
        _fields(item, ['guid', 'title', 'description']);
        _url(item['enclosure_url']);
        _check(
          item['enclosure_type'] == null || item['enclosure_type'] is String,
        );
        for (final key in ['duration_s', 'enclosure_length']) {
          if (item[key] != null) _check((item[key] as int) >= 0);
        }
        for (final key in ['published_at', 'estimated_publication']) {
          if (item[key] != null) {
            item[key] = _time(item[key]).millisecondsSinceEpoch;
          }
        }
        final position = item['feed_order'] as int?;
        _check(
          item.containsKey('feed_order') &&
              item['removed_from_feed'] == (position == null),
        );
        if (position != null) {
          _check(position >= 0 && position < 50000 && positions.add(position));
        }
      }
      if (db != null) {
        final texts = await const FeedLibrary().normalizeTexts([
          for (final e in items) ...[
            e['title'] as String,
            e['description'] as String,
          ],
        ]);
        await _exchange(db, (doc, items, texts));
      }
    } else {
      final state = row['state'] as _Json;
      final states = <EpisodeState>[];
      final listening = <int>{};
      for (final value in (state['episodes'] as List).cast<_Json>()) {
        final s = EpisodeState.fromJson(value);
        _check(
          s.status.json == value['status'] &&
              value['position_ms'] is int &&
              s.positionMs >= 0 &&
              (s.durationMs ?? 0) >= 0 &&
              ids.contains(s.episodeId) &&
              listening.add(s.episodeId),
        );
        _time(value['updated_at']);
        states.add(s);
      }
      _check(state.containsKey('queue'));
      QueueState? queue;
      if (state['queue'] case final q?) {
        _time((q as _Json)['updated_at']);
        queue = QueueState.fromJson(q);
        _check(
          queue.episodeIds.every(ids.contains) &&
              queue.episodeIds.toSet().length == queue.episodeIds.length,
        );
      }
      if (db != null) await _exchange(db, (states, queue));
      finished = true;
    }
  }
  _check(finished && found == count);
  return (created: created!, count: count, maxId: maxId);
}

Future<void> _readRecords(
  Uint8List bytes,
  Future<Object?> Function(Object?) save,
) async {
  await _worker((db) => _scan(bytes, db), save);
}

Future<LocalSnapshot> restoreLibrary(
  LocalStore store,
  String uuid,
  Uint8List bytes,
  BackupInfo info,
) => store.installLibrary(
  uuid,
  local: true,
  populate: (txn) async {
    await txn.rawUpdate(
      "UPDATE sqlite_sequence SET seq = max(seq, ?) WHERE name = 'local_episodes'",
      [info.maxId],
    );
    final ids = <int, int>{};
    final orders = <int, Map<int, int>>{};
    String? previous;
    late int podcast;
    await _readRecords(bytes, (record) async {
      if (record case (
        final List<EpisodeState> states,
        final QueueState? queue,
      )) {
        await store.writeStates(
          [
            for (final s in states)
              EpisodeState(
                episodeId: ids[s.episodeId]!,
                positionMs: s.positionMs,
                status: s.status,
                durationMs: s.durationMs,
                updatedAt: s.updatedAt,
              ),
          ],
          queue: queue == null
              ? null
              : QueueState(
                  episodeIds: [for (final id in queue.episodeIds) ids[id]!],
                  updatedAt: queue.updatedAt,
                ),
          transaction: txn,
        );
        return null;
      }
      final (doc, items, texts) = record as (_Json, List, List<String>);
      final url = doc['feed_url'] as String;
      if (url != previous) {
        previous = url;
        podcast = await txn.insert('local_podcasts', {
          for (final key in [
            'feed_url',
            'title',
            'author',
            'description',
            'image_url',
            'link',
          ])
            key: doc[key],
          'subscribed': doc['subscribed'] ? 1 : 0,
          'show_in_new_episodes': doc['show_in_new_episodes'] ? 1 : 0,
        });
        orders[podcast] = {};
        var batch = txn.batch();
        for (final alias in [url, ...doc['aliases'] as List]) {
          batch.insert('local_feed_aliases', {
            'url': alias,
            'podcast_id': podcast,
          });
          if (batch.length >= 128) {
            await batch.commit(noResult: true);
            batch = txn.batch();
          }
        }
        for (final hash in doc['ambiguous_guids'] as List) {
          batch.insert('local_ambiguous_guids', {
            'guid_hash': hash,
            'podcast_id': podcast,
          });
          if (batch.length >= 128) {
            await batch.commit(noResult: true);
            batch = txn.batch();
          }
        }
        await batch.commit(noResult: true);
      }
      var start = 0;
      while (start < items.length) {
        final batch = txn.batch();
        var size = 0;
        while (start + batch.length < items.length &&
            batch.length < 128 &&
            size < 128 * 1024) {
          final i = start + batch.length;
          final item = items[i] as _Json;
          batch.insert('local_episodes', {
            'podcast_id': podcast,
            for (final key in [
              'guid',
              'title',
              'published_at',
              'estimated_publication',
              'duration_s',
              'enclosure_url',
              'enclosure_type',
              'enclosure_length',
              'image_url',
              'link',
              'description',
            ])
              key: item[key],
            'removed_from_feed': item['removed_from_feed'] ? 1 : 0,
            'fingerprint': '',
            'search_title': texts[2 * i],
            'search_description': texts[2 * i + 1],
          });
          size +=
              texts[2 * i].length +
              texts[2 * i + 1].length +
              (item['description'] as String).length;
        }
        for (final value in await batch.commit()) {
          final item = items[start++] as _Json;
          final id = value as int;
          ids[item['id'] as int] = id;
          if (item['feed_order'] case final int position) {
            orders[podcast]![position] = id;
          }
        }
      }
      return null;
    });
    for (final entry in orders.entries) {
      final keys = entry.value.keys.toList()..sort();
      await txn.update(
        'local_podcasts',
        {
          'feed_episode_order': jsonEncode([
            for (final key in keys) entry.value[key],
          ]),
        },
        where: 'id = ?',
        whereArgs: [entry.key],
      );
    }
    final podcasts = await LocalCatalogue.listed(txn);
    await store.replacePodcasts(podcasts, {}, transaction: txn);
    for (final p in podcasts) {
      final list = await LocalCatalogue.episodeList(txn, p.id, null);
      await LocalStore.writeEpisodes(
        txn,
        p.id,
        list!.value,
        EpisodeListInfo(p.episodesVersion, null),
      );
    }
    return LocalStore.readSnapshot(txn);
  },
);

import 'dart:convert';

import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';

import '../core/models.dart';
import 'errors.dart';
import 'linux.dart';

enum StepKind { episode, queue, subscribed, showInNewEpisodes }

class ChangeStep {
  const ChangeStep(this.kind, this.id, this.before, this.after, {this.feedUrl});

  final StepKind kind;
  final int? id;
  final Object? before;
  final Object? after;
  final String? feedUrl;

  Json get target => {
    'kind': kind.name,
    if (kind == StepKind.episode) 'episodeId': id,
    if (kind == StepKind.subscribed || kind == StepKind.showInNewEpisodes)
      'podcastId': id,
  };

  ChangeStep withValues(Object? before, Object? after) =>
      ChangeStep(kind, id, before, after, feedUrl: feedUrl);

  Json toJson() => {
    'kind': kind.name,
    if (id != null) 'id': id,
    if (feedUrl != null) 'feedUrl': feedUrl,
    'before': _encode(before),
    'after': _encode(after),
  };

  static Object? _encode(Object? value) => switch (value) {
    EpisodeState() => value.toJson(),
    QueueState() => value.toJson(),
    _ => value,
  };

  factory ChangeStep.fromJson(Json json) {
    final kind = StepKind.values.byName(json['kind'] as String);
    Object? decode(Object? value) {
      if (value == null) return null;
      return switch (kind) {
        StepKind.episode => EpisodeState.fromJson(value as Json),
        StepKind.queue => QueueState.fromJson(value as Json),
        _ => value,
      };
    }

    return ChangeStep(
      kind,
      json['id'] as int?,
      decode(json['before']),
      decode(json['after']),
      feedUrl: json['feedUrl'] as String?,
    );
  }
}

class JournalEntry {
  JournalEntry._(Row row)
    : state = row['state'] as String,
      reversedBy = row['reversed_by'] as int?,
      steps = [
        for (final step in jsonDecode(row['steps'] as String) as List)
          ChangeStep.fromJson(step as Json),
      ];

  final String state;
  final int? reversedBy;
  final List<ChangeStep> steps;
}

class ChangeJournal {
  ChangeJournal(String file) : _db = _open(file) {
    try {
      _db.execute('PRAGMA busy_timeout = 5000');
      _db.execute('PRAGMA synchronous = FULL');
      _transaction(() {
        _db.execute('''
          CREATE TABLE IF NOT EXISTS changes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            scope TEXT NOT NULL,
            tool TEXT NOT NULL,
            time TEXT NOT NULL,
            steps TEXT NOT NULL,
            summary TEXT NOT NULL,
            state TEXT NOT NULL DEFAULT 'pending',
            reverses INTEGER,
            reversed_by INTEGER
          )
        ''');
        _db.execute(
          "UPDATE changes SET state = 'uncertain' WHERE state = 'pending'",
        );
        _prune();
      });
    } catch (_) {
      _db.close();
      rethrow;
    }
  }

  final Database _db;

  static Database _open(String file) {
    secureJournalDirectory(path.dirname(file));
    secureJournalFiles(file);
    final db = sqlite3.open(file);
    try {
      secureJournalFiles(file);
      return db;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  void close() => _db.close();

  int begin(
    String scope,
    String tool,
    DateTime time,
    List<ChangeStep> steps, {
    int? reverses,
  }) => _transaction(() {
    _db.execute(
      'INSERT INTO changes (scope, tool, time, steps, summary, reverses) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      [
        scope,
        tool,
        formatTime(time),
        _encode(steps),
        _summary(steps),
        reverses,
      ],
    );
    final id = _db.lastInsertRowId;
    if (reverses != null) {
      _db.execute(
        "UPDATE changes SET reversed_by = ? WHERE id = ? AND scope = ? "
        "AND state = 'applied' AND reversed_by IS NULL",
        [id, reverses, scope],
      );
      if (_db.updatedRows == 0) {
        throw const ToolFailure('conflict', 'This change cannot be undone.');
      }
    }
    return id;
  });

  void finish(int id, List<ChangeStep> steps) => _transaction(() {
    _db.execute(
      "UPDATE changes SET state = 'applied', steps = ?, summary = ? WHERE id = ?",
      [_encode(steps), _summary(steps), id],
    );
    if (_db.updatedRows == 0) {
      throw const ToolFailure(
        'storage',
        'The journal entry is no longer available.',
      );
    }
    _prune();
  });

  void uncertain(int id) => _transaction(() {
    _db.execute("UPDATE changes SET state = 'uncertain' WHERE id = ?", [id]);
    _prune();
  });

  void cancel(int id) => _transaction(() {
    _db.execute('UPDATE changes SET reversed_by = NULL WHERE reversed_by = ?', [
      id,
    ]);
    _db.execute('DELETE FROM changes WHERE id = ?', [id]);
  });

  JournalEntry? get(String scope, int id) {
    final rows = _db.select(
      'SELECT state, reversed_by, steps FROM changes WHERE scope = ? AND id = ?',
      [scope, id],
    );
    return rows.isEmpty ? null : JournalEntry._(rows.single);
  }

  List<Json> recent(String scope, int limit) => [
    for (final row in _db.select(
      'SELECT id, tool, time, state, summary, reverses, reversed_by FROM changes '
      'WHERE scope = ? ORDER BY id DESC LIMIT ?',
      [scope, limit],
    ))
      {
        'changeId': row['id'],
        'tool': row['tool'],
        'time': row['time'],
        'state': row['state'],
        'summary': row['summary'],
        if (row['reverses'] != null) 'reverses': row['reverses'],
        if (row['reversed_by'] != null) 'reversedBy': row['reversed_by'],
      },
  ];

  T _transaction<T>(T Function() write) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final result = write();
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void _prune() => _db.execute('''
    DELETE FROM changes WHERE id IN (
      SELECT id FROM changes WHERE state IN ('applied', 'uncertain')
      ORDER BY id DESC LIMIT -1 OFFSET 500
    )
  ''');
}

String _encode(List<ChangeStep> steps) => jsonEncode(steps);

String _summary(List<ChangeStep> steps) {
  final episodes = steps.where((step) => step.kind == StepKind.episode).length;
  final kinds = steps.map((step) => step.kind).toSet();
  return [
    if (episodes > 0) '$episodes episode ${episodes == 1 ? 'state' : 'states'}',
    if (kinds.contains(StepKind.queue)) 'queue',
    if (kinds.contains(StepKind.subscribed)) 'subscription',
    if (kinds.contains(StepKind.showInNewEpisodes)) 'New episodes visibility',
  ].join(', ');
}

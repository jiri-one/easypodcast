part of 'podcast_tools.dart';

extension _PodcastWrites on PodcastTools {
  Future<Json> _subscribe(String url) async {
    final feedUrl = url.trim();
    if (feedUrl.isEmpty) throw invalidInput('Enter a feed URL.');
    final state = await _cache.state();
    final before = await _cache.podcasts(forWrite: true);
    try {
      return await _write(
        'podcast_subscribe',
        state,
        [ChangeStep(StepKind.subscribed, null, null, true, feedUrl: feedUrl)],
        (sent) async {
          sent();
          final podcast = await _api.subscribe(feedUrl);
          if (!podcast.subscribed) {
            throw const FormatException('Subscription not confirmed');
          }
          final already = before[podcast.id]?.subscribed == true;
          return _WriteResult(
            already
                ? const []
                : [
                    ChangeStep(
                      StepKind.subscribed,
                      podcast.id,
                      false,
                      true,
                      feedUrl: podcast.feedUrl,
                    ),
                  ],
            {'podcast': _podcastSummary(podcast), 'alreadySubscribed': already},
          );
        },
      );
    } on ApiException catch (error) {
      if (error.statusCode == 422) throw invalidInput(error.message);
      rethrow;
    }
  }

  Future<Json> _unsubscribe(int id) async {
    final state = await _cache.state();
    final podcast = await _requirePodcast(id, forWrite: true);
    if (!podcast.subscribed) {
      return {'podcast': _podcastSummary(podcast), 'unchanged': true};
    }
    final step = ChangeStep(
      StepKind.subscribed,
      id,
      true,
      false,
      feedUrl: podcast.feedUrl,
    );
    return _write('podcast_unsubscribe', state, [step], (sent) async {
      sent();
      await _api.unsubscribe(id);
      return _WriteResult(
        [step],
        {'podcast': _podcastSummary(podcast.copyWith(subscribed: false))},
      );
    });
  }

  Future<Json> _podcastUpdate(int id, bool show) async {
    final state = await _cache.state();
    final podcast = await _requirePodcast(id, forWrite: true);
    if (podcast.showInNewEpisodes == show) {
      return {'podcast': _podcastSummary(podcast), 'unchanged': true};
    }
    final step = ChangeStep(StepKind.showInNewEpisodes, id, !show, show);
    return _write('podcast_update', state, [step], (sent) async {
      sent();
      await _api.setShowInNewEpisodes(id, show);
      return _WriteResult(
        [step],
        {'podcast': _podcastSummary(podcast.copyWith(showInNewEpisodes: show))},
      );
    });
  }

  Future<Json> _changeFeed(int id, String url) async {
    final feedUrl = url.trim();
    if (feedUrl.isEmpty) throw invalidInput('Enter a feed URL.');
    final state = await _cache.state();
    final podcast = await _requirePodcast(id, forWrite: true);
    if (!podcast.subscribed) {
      throw const ToolFailure(
        'not_found',
        'Subscribe to the podcast before changing its feed.',
      );
    }
    if (feedUrl == podcast.feedUrl) {
      return {'podcast': _podcastSummary(podcast), 'unchanged': true};
    }
    final step = ChangeStep(StepKind.feedUrl, id, podcast.feedUrl, feedUrl);
    return _write('podcast_change_feed', state, [step], (sent) async {
      sent();
      final updated = await _api.changeFeed(id, feedUrl);
      final unchanged = updated.feedUrl == podcast.feedUrl;
      return _WriteResult(
        unchanged ? const [] : [step.withValues(step.before, updated.feedUrl)],
        {'podcast': _podcastSummary(updated), if (unchanged) 'unchanged': true},
      );
    });
  }

  Future<Json> _episodeUpdate(Json args) async {
    var ids = (args['episodeIds'] as List).cast<int>();
    final status = switch (args['status']) {
      'played' => EpisodeStatus.played,
      'unplayed' => EpisodeStatus.none,
      'dismissed' => EpisodeStatus.dismissed,
      _ => throw invalidInput('Choose played, unplayed or dismissed.'),
    };
    final older = args['andOlder'] == true;
    if (older && (ids.length != 1 || status != EpisodeStatus.dismissed)) {
      throw invalidInput(
        'andOlder requires exactly one episode ID and dismissed status.',
      );
    }
    var state = await _cache.state();
    final notFound = <int>{};
    final unchanged = <int>[];
    final skipped = <Json>[];
    if (older) {
      final boundary = ids.single;
      final episode = await _findEpisode(boundary);
      if (episode == null) {
        return _episodeUpdateResult(notFound: [boundary]);
      }
      final podcast = (await _cache.podcasts())[episode.podcastId];
      final episodes = await _cache.episodes(
        episode.podcastId,
        podcast?.episodesVersion,
      );
      state = await _cache.state();
      final selected = state.stateOf(boundary);
      final queued = state.visibleQueue.toSet();
      if (selected.isDismissed) {
        unchanged.add(boundary);
      } else if (!selected.isNew || queued.contains(boundary)) {
        skipped.add({
          'episodeId': boundary,
          'reason': selected.isPlayed
              ? 'played'
              : selected.isInProgress
              ? 'started'
              : 'queued',
        });
      }
      ids = [
        for (final item in olderNewEpisodes(
          episodes,
          boundary,
          state.stateOf,
          queued,
        ))
          item.id,
      ];
      if (ids.length > 5000) {
        throw invalidInput(
          'More than 5000 episodes would change. Dismiss from an older episode first.',
        );
      }
    } else if (status == EpisodeStatus.none) {
      final unchecked = ids
          .where((id) => !state.episodes.containsKey(id))
          .toList();
      if (unchecked.isNotEmpty) {
        final found = await fetchAll(unchecked, _findEpisode);
        for (final (index, episode) in found.indexed) {
          if (episode == null) notFound.add(unchecked[index]);
        }
        state = await _cache.state();
      }
    }
    final now = _clock();
    final steps = <ChangeStep>[];
    for (final id in ids) {
      if (notFound.contains(id)) continue;
      final current = state.stateOf(id);
      if (current.isPlayed && status == EpisodeStatus.dismissed) {
        skipped.add({'episodeId': id, 'reason': 'played'});
      } else if (current.status == status && current.positionMs == 0) {
        unchanged.add(id);
      } else {
        steps.add(_stateStep(state, id, status, now));
      }
    }
    if (steps.isEmpty) {
      return _episodeUpdateResult(
        unchanged: unchanged,
        skipped: skipped,
        notFound: notFound,
      );
    }
    return _write('episode_update', state, steps, (sent) async {
      sent();
      final push = await _push(state, steps);
      return _WriteResult(
        push.applied,
        _episodeUpdateResult(
          updated: push.applied.map((step) => step.id!),
          unchanged: unchanged,
          skipped: [...skipped, ...push.skippedEpisodes],
          notFound: [...notFound, ...push.reply.unknown],
        ),
        failure: push.clockFailure,
      );
    });
  }

  Future<Episode?> _findEpisode(int id) async {
    try {
      return (await _api.episode(id)).episode;
    } on ApiException catch (error) {
      if (error.statusCode == 404) return null;
      rethrow;
    }
  }

  Future<Json> _queueSet(Json args) async {
    final expected = args['expectedUpdatedAt'] as String?;
    if (expected != null) {
      final time = DateTime.tryParse(expected);
      if (time == null || formatTime(time) != expected) {
        throw invalidInput('Use the UTC timestamp returned by queue_get.');
      }
    }
    final ids = (args['episodeIds'] as List).cast<int>();
    var state = await _cache.state();
    if (expected != _time(state.queue?.updatedAt)) throw _queueConflict;
    final podcasts = ids.isEmpty
        ? const <int, Podcast>{}
        : await _cache.podcasts();
    final episodes = ids.isEmpty
        ? const <Episode>[]
        : await _cache.episodeLists(podcasts.values);
    final requested = ids.toSet();
    final known = {
      for (final episode in episodes)
        if (requested.contains(episode.id)) episode.id: episode,
    };
    // A feed with no history can enter the catalogue as soon as its episode is queued.
    final otherEpisodes = await fetchAll(
      ids.where((id) => !known.containsKey(id)),
      _findEpisode,
    );
    if (ids.isNotEmpty) {
      state = await _cache.state();
      if (expected != _time(state.queue?.updatedAt)) throw _queueConflict;
    }
    final now = _clock();
    final stored = state.queue?.episodeIds.toSet() ?? {};
    final wanted = <int>[];
    final dropped = <int>[];
    final steps = <ChangeStep>[];
    for (final id in ids) {
      if (state.stateOf(id).isFinished) {
        if (stored.contains(id)) {
          dropped.add(id);
          continue;
        }
        steps.add(_stateStep(state, id, EpisodeStatus.none, now));
      }
      wanted.add(id);
    }
    steps.add(
      ChangeStep(
        StepKind.queue,
        null,
        state.queue,
        QueueState(
          episodeIds: wanted,
          updatedAt: stampAfter(state.queue?.updatedAt ?? oldestTime, now),
        ),
      ),
    );
    return _write('queue_set', state, steps, (sent) async {
      sent();
      final push = await _push(state, steps);
      final queue = push.reply.queue;
      final result = ListeningState(
        StateSnapshot(
          episodes: [...state.episodes.values, ...push.reply.episodes],
          queue: queue,
          serverTime: now,
        ),
        state.serverId,
      );
      final view = _EpisodeView(result, podcasts, now);
      return _WriteResult(
        push.applied,
        {
          'episodes': _queueSummaries(view, [
            ...known.values,
            ...otherEpisodes.nonNulls,
          ]),
          'updatedAt': _time(queue?.updatedAt),
          'reset': push.applied
              .where((step) => step.kind == StepKind.episode)
              .map((step) => step.id!)
              .toList(),
          'dropped': dropped,
          'notFound': push.reply.unknown,
          if (push.skippedEpisodes.isNotEmpty) 'skipped': push.skippedEpisodes,
        },
        failure:
            push.clockFailure ??
            (push.lost.any((step) => step.kind == StepKind.queue)
                ? ToolFailure('conflict', _queueConflict.message, push.details)
                : null),
      );
    });
  }

  Future<Json> _undo(int changeId) async {
    final state = await _cache.state();
    final entry = journal.get(_scope(state), changeId);
    if (entry == null) {
      throw const ToolFailure('not_found', 'Change not found for this server.');
    }
    final reversed = [
      for (final step in entry.steps) step.withValues(step.after, step.before),
    ];
    return _write('change_undo', state, reversed, (sent) async {
      final stateWrite =
          reversed.first.kind == StepKind.episode ||
          reversed.first.kind == StepKind.queue;
      final listening = stateWrite ? await _cache.state() : state;
      final podcasts = stateWrite
          ? const <int, Podcast>{}
          : await _cache.podcasts(forWrite: true);
      final changed = [
        for (final step in reversed)
          if (!_stillCurrent(step, listening, podcasts)) step.target,
      ];
      if (changed.isNotEmpty) throw _undoConflict(changed);
      if (!stateWrite) {
        final step = reversed.single;
        final id = step.id!;
        if (step.kind == StepKind.feedUrl) {
          sent();
          final podcast = await _api.changeFeed(id, step.after as String);
          return _WriteResult(
            [step.withValues(step.before, podcast.feedUrl)],
            {'reverses': changeId},
          );
        }
        final restore = step.after as bool;
        sent();
        if (step.kind == StepKind.showInNewEpisodes) {
          await _api.setShowInNewEpisodes(id, restore);
        } else if (restore) {
          final podcast = await _api.subscribe(step.feedUrl!);
          if (podcast.id != id || !podcast.subscribed) {
            throw const FormatException('Restored subscription not confirmed');
          }
        } else {
          await _api.unsubscribe(id);
        }
        return _WriteResult([step], {'reverses': changeId});
      }
      final now = _clock();
      final steps = [for (final step in reversed) _stampUndo(step, now)];
      sent();
      final push = await _push(listening, steps);
      final incomplete = [
        for (final step in steps)
          if (push.lost.contains(step) || push.reply.unknown.contains(step.id))
            step.target,
      ];
      return _WriteResult(
        push.applied,
        {'reverses': changeId},
        failure:
            push.clockFailure ??
            (incomplete.isEmpty ? null : _undoConflict(incomplete)),
      );
    }, reverses: changeId);
  }

  Future<_StatePush> _push(ListeningState state, List<ChangeStep> steps) async {
    final reply = await _api.pushState(
      serverId: state.serverId,
      episodes: [
        for (final step in steps)
          if (step.after case final EpisodeState value) value,
      ],
      queue: steps.last.after is QueueState
          ? steps.last.after as QueueState
          : null,
    );
    final applied = <ChangeStep>[];
    final lost = <ChangeStep>[];
    final unknown = reply.unknown.toSet();
    final echoed = {for (final state in reply.episodes) state.episodeId: state};
    for (final step in steps) {
      final id = step.id;
      if (reply.future.contains(id) || unknown.contains(id)) continue;
      final sent = step.after;
      if (sent is QueueState) {
        final expected = QueueState(
          episodeIds: sent.episodeIds
              .where((id) => !unknown.contains(id))
              .toList(),
          updatedAt: sent.updatedAt,
        );
        if (_sameQueue(expected, reply.queue)) {
          applied.add(step.withValues(step.before, reply.queue));
        } else {
          lost.add(step);
        }
      } else {
        final actual = echoed[id];
        if (actual == null) throw const FormatException('Missing episode echo');
        if (_sameState(sent as EpisodeState, actual)) {
          applied.add(step.withValues(step.before, actual));
        } else {
          lost.add(step);
        }
      }
    }
    return _StatePush(reply, applied, lost);
  }

  Future<Json> _write(
    String tool,
    ListeningState state,
    List<ChangeStep> steps,
    Future<_WriteResult> Function(void Function() sent) perform, {
    int? reverses,
  }) async {
    final id = journal.begin(
      _scope(state),
      tool,
      _clock(),
      steps,
      reverses: reverses,
    );
    var sent = false;
    late final _WriteResult result;
    try {
      result = await perform(() => sent = true);
      if (result.applied.isEmpty) {
        journal.cancel(id);
      } else {
        journal.finish(id, result.applied);
      }
    } catch (error) {
      if (!sent ||
          (error is ApiException &&
              error.statusCode >= 400 &&
              error.statusCode < 500)) {
        journal.cancel(id);
        if (error case ApiException(statusCode: 422, :final message)
            when steps.first.kind == StepKind.feedUrl) {
          throw invalidInput(message);
        }
        rethrow;
      }
      try {
        journal.uncertain(id);
      } on SqliteException {
        // A pending entry is recovered when the journal next opens.
      }
      throw ToolFailure(
        'partial_write',
        'Could not verify the write. Inspect the library and change journal before retrying.',
        {'changeId': id, 'cause': describeError(error).code},
      );
    }
    final change = {if (result.applied.isNotEmpty) 'changeId': id};
    if (result.failure case final ToolFailure failure) {
      throw ToolFailure(failure.code, failure.message, {
        ...failure.details,
        ...change,
      });
    }
    return {...result.data, ...change};
  }
}

class _WriteResult {
  const _WriteResult(this.applied, this.data, {this.failure});

  final List<ChangeStep> applied;
  final Json data;
  final ToolFailure? failure;
}

class _StatePush {
  _StatePush(this.reply, this.applied, this.lost);

  final StatePushResult reply;
  final List<ChangeStep> applied;
  final List<ChangeStep> lost;

  List<Json> get skippedEpisodes => [
    for (final step in lost)
      if (step.kind == StepKind.episode)
        {'episodeId': step.id, 'reason': 'changedElsewhere'},
  ];

  Json get details {
    final skipped = skippedEpisodes;
    return {
      if (skipped.isNotEmpty) 'skipped': skipped,
      if (reply.unknown.isNotEmpty) 'notFound': reply.unknown,
    };
  }

  ToolFailure? get clockFailure => reply.future.isEmpty
      ? null
      : ToolFailure(
          'clock',
          'The server rejected a timestamp more than 24 hours ahead. Check this computer’s clock.',
          details,
        );
}

const _queueConflict = ToolFailure(
  'conflict',
  'The queue changed. Read it again with queue_get.',
);

ToolFailure _undoConflict(List<Json> steps) => ToolFailure(
  'conflict',
  'Some values changed since the recorded write.',
  {'steps': steps},
);

Json _episodeUpdateResult({
  Iterable<int> updated = const [],
  List<int> unchanged = const [],
  List<Json> skipped = const [],
  Iterable<int> notFound = const [],
}) => {
  'updated': updated.toList(),
  'unchanged': unchanged,
  'skipped': skipped,
  'notFound': notFound.toList(),
};

ChangeStep _stateStep(
  ListeningState state,
  int id,
  EpisodeStatus status,
  DateTime now,
) {
  final current = state.episodes[id];
  return ChangeStep(
    StepKind.episode,
    id,
    current,
    EpisodeState(
      episodeId: id,
      status: status,
      positionMs: 0,
      durationMs: current?.durationMs,
      updatedAt: stampAfter(current?.updatedAt ?? oldestTime, now),
    ),
  );
}

bool _stillCurrent(
  ChangeStep step,
  ListeningState state,
  Map<int, Podcast> podcasts,
) => switch (step.kind) {
  StepKind.episode => _sameState(
    step.before as EpisodeState?,
    state.episodes[step.id],
  ),
  StepKind.queue => _sameQueue(step.before as QueueState?, state.queue),
  StepKind.subscribed =>
    step.before == (podcasts[step.id]?.subscribed ?? false),
  StepKind.showInNewEpisodes =>
    podcasts[step.id] == null ||
        podcasts[step.id]!.showInNewEpisodes == step.before,
  StepKind.feedUrl => podcasts[step.id]?.feedUrl == step.before,
};

ChangeStep _stampUndo(ChangeStep step, DateTime now) {
  if (step.kind == StepKind.queue) {
    final before = step.before as QueueState;
    final restore = step.after as QueueState?;
    return step.withValues(
      before,
      QueueState(
        episodeIds: restore?.episodeIds ?? const [],
        updatedAt: stampAfter(before.updatedAt, now),
      ),
    );
  }
  final before = step.before as EpisodeState;
  final restore = step.after as EpisodeState? ?? EpisodeState.initial(step.id!);
  return step.withValues(
    before,
    EpisodeState(
      episodeId: restore.episodeId,
      positionMs: restore.positionMs,
      status: restore.status,
      durationMs: restore.durationMs,
      updatedAt: stampAfter(before.updatedAt, now),
    ),
  );
}

bool _sameState(EpisodeState? a, EpisodeState? b) => a == null || b == null
    ? a == b
    : a.episodeId == b.episodeId &&
          a.updatedAt.isAtSameMomentAs(b.updatedAt) &&
          a.status == b.status &&
          a.positionMs == b.positionMs &&
          a.durationMs == b.durationMs;

bool _sameQueue(QueueState? a, QueueState? b) => a == null || b == null
    ? a == b
    : a.updatedAt.isAtSameMomentAs(b.updatedAt) &&
          a.episodeIds.length == b.episodeIds.length &&
          a.episodeIds.indexed.every(
            (item) => item.$2 == b.episodeIds[item.$1],
          );

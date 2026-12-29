import 'dart:async';

import 'package:easypodcast/core/downloads.dart';
import 'package:easypodcast/core/library.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/core/settings.dart';
import 'package:easypodcast/core/sync.dart';
import 'package:easypodcast/player/player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<EpisodePlayer> openSilentPlayer(
  SilentEngine engine,
  Library library,
  SyncService sync, {
  DateTime Function() clock = nowUtc,
}) async {
  SharedPreferences.setMockInitialValues({'autoplayQueue': false});
  final settings = await Settings.load();
  addTearDown(settings.dispose);
  final player = EpisodePlayer(
    library: library,
    sync: sync,
    downloads: _NoDownloads(),
    settings: settings,
    engine: engine,
    clock: clock,
  );
  addTearDown(player.dispose);
  return player;
}

/// Presses play once between the stop and the replacement of the library.
List<int?> restartAfterStop(EpisodePlayer player, SyncService sync) {
  final stopped = <int?>[];
  sync.stopPlayer = () async {
    stopped.add(player.current?.id);
    await player.stop();
    if (stopped.length == 1) Timer.run(() => unawaited(player.resume()));
  };
  return stopped;
}

class _NoDownloads extends Fake implements DownloadService {
  @override
  String? localFileOf(int episodeId) => null;
}

class SilentEngine implements PlaybackEngine {
  final _changes = StreamController<void>.broadcast(sync: true);
  @override
  Stream<void> get changes => _changes.stream;
  @override
  Stream<PlaybackInterruption> get interruptions => const Stream.empty();
  @override
  Duration position = Duration.zero;
  @override
  Duration get bufferedPosition => position;
  @override
  Duration get duration => const Duration(hours: 1);
  @override
  ProcessingState processingState = ProcessingState.ready;
  @override
  bool playing = false;

  void complete() {
    position = duration;
    processingState = ProcessingState.completed;
    _changes.add(null);
  }

  @override
  Future<void> prepareToPlay() async {}
  @override
  Future<void> load(Uri uri, Duration position) async =>
      this.position = position;
  @override
  Future<void> setSpeed(double speed) async {}
  @override
  Future<void> play({
    required void Function(Object, StackTrace) onError,
  }) async => playing = true;
  @override
  Future<void> pause() async => playing = false;
  @override
  Future<void> seek(Duration position) async => this.position = position;
  @override
  Future<void> stop() async => playing = false;
  @override
  Future<void> releaseFocus() async {}
  @override
  Future<void> dispose() => _changes.close();
}

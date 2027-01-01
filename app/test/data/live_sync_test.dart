import 'dart:async';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/core/settings.dart';
import 'package:easypodcast/core/sync.dart';
import 'package:easypodcast/data/local_store.dart';
import 'package:easypodcast/platform/android_platform.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_server.dart';

void main() {
  late TestClock clock;
  late FakeServer server;
  late List<int> episodes;
  late Settings settings;

  setUpAll(sqfliteFfiInit);
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    settings = await Settings.load();
  });
  tearDown(() => settings.dispose());

  Future<Device> open({Stream<bool>? networkUp, TestClock? deviceClock}) async {
    clock = TestClock();
    server = FakeServer(clock)..addPodcast(1, 'Garden Talk');
    episodes = server.addEpisodes(1, 3);
    return Device.open(
      server,
      db: await LocalStore.open(
        databaseFactoryFfiNoIsolate,
        inMemoryDatabasePath,
      ),
      settings: settings,
      networkUp: networkUp,
      deviceClock: deviceClock,
      initialBackoff: const Duration(seconds: 5),
      maxBackoff: const Duration(minutes: 5),
    );
  }

  void foreground(Device device) =>
      device.sync.didChangeAppLifecycleState(AppLifecycleState.resumed);

  void background(Device device) =>
      device.sync.didChangeAppLifecycleState(AppLifecycleState.hidden);

  EpisodeState sample(
    int id,
    int position, {
    int? duration,
    EpisodeStatus status = EpisodeStatus.none,
  }) {
    clock.advance(const Duration(seconds: 1));
    return EpisodeState(
      episodeId: id,
      positionMs: position,
      status: status,
      updatedAt: clock.now,
      durationMs: duration,
    );
  }

  testWidgets('live requests follow the session, lifecycle and switch', (
    tester,
  ) async {
    final phone = await open();
    final calls = phone.api.liveStateRequests;
    final release = Completer<void>();
    try {
      expect(settings.liveUpdates, isTrue);
      await phone.login('phone');
      foreground(phone);
      expect(calls, isEmpty);
      background(phone);
      await phone.sync.start();
      await phone.sync.whenIdle();
      expect(calls, isEmpty);
      settings.liveUpdates = false;
      foreground(phone);
      await phone.sync.whenIdle();
      expect(calls, isEmpty);

      settings.liveUpdates = true;
      expect(calls.single.wait, const Duration(seconds: 50));
      phone.api.beforeLiveStateReply = () => release.future;
      final id = episodes.first;
      server.push([sample(id, 120000)], null);
      await tester.pump();
      expect(phone.library.stateOf(id).positionMs, 0);
      background(phone);
      expect(calls.single.abort!.isCompleted, isTrue);
      release.complete();
      await tester.pump();
      expect(phone.library.stateOf(id).positionMs, 0);
      expect(calls, hasLength(1));

      foreground(phone);
      await tester.pump();
      await phone.sync.whenIdle();
      expect(phone.library.stateOf(id).positionMs, 120000);
      final beforeDisable = calls.last.abort!;
      expect(beforeDisable.isCompleted, isFalse);
      settings.liveUpdates = false;
      expect(beforeDisable.isCompleted, isTrue);
      settings.liveUpdates = true;
      final beforeStop = calls.last.abort!;
      expect(beforeStop.isCompleted, isFalse);
      await phone.sync.stop();
      expect(beforeStop.isCompleted, isTrue);

      await phone.sync.start();
      await phone.sync.whenIdle();
      final beforeLogout = calls.last.abort!;
      expect(beforeLogout.isCompleted, isFalse);
      await phone.sync.logout();
      expect(beforeLogout.isCompleted, isTrue);
      final count = calls.length;
      background(phone);
      foreground(phone);
      await tester.pump();
      expect(calls, hasLength(count));
      await phone.login('phone');
      expect(calls, hasLength(count + 1));
    } finally {
      if (!release.isCompleted) release.complete();
      await phone.close();
    }
  });

  testWidgets('live replies use their own ETag during local playback', (
    tester,
  ) async {
    final phone = await open();
    final release = Completer<void>();
    try {
      await phone.loginAndStart('phone');
      final id = episodes.first;
      final savedTag = phone.store.meta(MetaKey.stateEtag);
      phone.sync.setPlayingEpisode(id);
      foreground(phone);
      await phone.sync.whenIdle();
      final calls = phone.api.liveStateRequests;
      expect(calls.single.etag, savedTag);

      var replies = 0;
      phone.api.beforeLiveStateReply = () async {
        if (++replies > 1) await release.future;
      };
      final queued = episodes.last;
      server.push([
        sample(id, 120000),
      ], QueueState(episodeIds: [queued], updatedAt: clock.now));
      final remoteTag = (await phone.api.fetchState())!.etag;
      await tester.pump();
      expect(phone.library.queue.map((item) => item.id), [queued]);
      expect(phone.library.stateOf(id).positionMs, 0);
      expect(phone.api.pushCalls, 0);
      expect(phone.store.meta(MetaKey.stateEtag), savedTag);
      expect(calls.map((call) => call.etag), [savedTag, remoteTag]);
      expect(replies, 1);
    } finally {
      release.complete();
      await phone.close();
    }
  });

  testWidgets(
    'live replies fetch missing episodes and recover a changed server identity',
    (tester) async {
      final phone = await open();
      try {
        await phone.loginAndStart('phone');
        foreground(phone);
        await phone.sync.whenIdle();
        final id = server.addEpisodes(1, 1).single;
        server.push([], QueueState(episodeIds: [id], updatedAt: clock.now));
        await tester.pump();
        await phone.sync.whenIdle();
        expect(phone.library.episode(id), isNotNull);
        expect(phone.library.queue.map((item) => item.id), [id]);

        final calls = phone.api.liveStateRequests;
        final oldWait = calls.last.abort!;
        final count = calls.length;
        server.serverId = 'f85c6188-ba98-4c4b-9c44-8542d14927be';
        server.states.clear();
        server.queue = null;
        server.push([sample(episodes.first, 120000)], null);
        await tester.pump();
        await phone.sync.whenIdle();
        expect(oldWait.isCompleted, isTrue);
        expect(phone.store.meta(MetaKey.serverId), server.serverId);
        expect(phone.library.queue, isEmpty);
        expect(phone.library.stateOf(episodes.first).positionMs, 120000);
        expect(calls.length, greaterThan(count));
        expect(calls.last.abort!.isCompleted, isFalse);
      } finally {
        await phone.close();
      }
    },
  );

  testWidgets(
    'live watch reports show immediately, even with a quiet position',
    (tester) async {
      final phone = await open();
      final messages = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        watchChannel,
        (call) async => messages.add(call.method),
      );
      try {
        final [id, other, _] = episodes;
        server.push([sample(id, 120000)], null);
        await phone.loginAndStart('phone');
        foreground(phone);
        await phone.sync.whenIdle();
        var notifications = 0;
        phone.library.addListener(() => notifications++);

        server.watch = WatchEpisodes(picked: [id], downloaded: []);
        await tester.pump();
        expect(phone.library.watch!.picked, [id]);
        expect(notifications, 1);
        expect(messages, ['refreshWatch']);

        server.push([sample(id, 125000)], null);
        server.watch = WatchEpisodes(picked: [id], downloaded: [id, other]);
        await tester.pump();
        expect(notifications, 2);
        expect(phone.library.watch!.downloaded, [id, other]);
        expect(phone.library.stateOf(id).positionMs, 125000);
        expect(messages, ['refreshWatch']);
        await tester.pump(const Duration(seconds: 60));
        expect(notifications, 2);

        server.watch = null;
        await tester.pump();
        expect(notifications, 3);
        expect(phone.library.watch, isNull);

        server.push([sample(id, 0, status: EpisodeStatus.played)], null);
        await tester.pump();
        server.watch = WatchEpisodes(picked: [id], downloaded: []);
        await tester.pump();
        messages.clear();
        server.push([sample(id, 0)], null);
        await tester.pump();
        expect(messages, ['refreshWatch']);
      } finally {
        await phone.close();
      }
    },
  );

  testWidgets('a live pick brings in an episode the library has not seen yet', (
    tester,
  ) async {
    final phone = await open();
    try {
      await phone.loginAndStart('phone');
      foreground(phone);
      await phone.sync.whenIdle();
      server.addPodcast(2, 'Another show', subscribed: false);
      final id = server.addEpisodes(2, 1).single;
      server.watch = WatchEpisodes(picked: [id], downloaded: []);
      await tester.pump();
      await phone.sync.whenIdle();
      expect(phone.library.watch!.picked, [id]);
      expect(phone.library.episode(id), isNotNull);
    } finally {
      await phone.close();
    }
  });

  testWidgets('a return to the foreground shows a remote position at once', (
    tester,
  ) async {
    final phone = await open();
    try {
      final id = episodes.first;
      server.push([sample(id, 120000)], null);
      await phone.loginAndStart('phone');
      foreground(phone);
      await phone.sync.whenIdle();
      background(phone);
      var notifications = 0;
      phone.library.addListener(() => notifications++);

      server.push([sample(id, 900000)], null);
      foreground(phone);
      await tester.pump();
      await phone.sync.whenIdle();
      expect(phone.library.stateOf(id).positionMs, 900000);
      expect(notifications, 1);
    } finally {
      await phone.close();
    }
  });

  test(
    'a live reply during a server identity reset keeps sync working',
    () async {
      final phone = await open();
      final releaseDb = Completer<void>();
      final releaseLive = Completer<void>();
      try {
        await phone.loginAndStart('phone');
        final dbBusy = Completer<void>();
        final blocked = phone.db.transaction((_) async {
          dbBusy.complete();
          await releaseDb.future;
        });
        await dbBusy.future;
        phone.api.beforeLiveStateReply = () => releaseLive.future;
        server.serverId = 'f85c6188-ba98-4c4b-9c44-8542d14927be';
        server.push([sample(episodes.first, 120000)], null);
        foreground(phone);
        await settle();
        releaseLive.complete();
        await settle();
        releaseDb.complete();
        await blocked;
        await settle();
        // A stuck sync would make whenIdle() spin, so give it real time.
        await settle(const Duration(milliseconds: 500));
        expect(phone.store.meta(MetaKey.serverId), server.serverId);
        expect(phone.library.episode(episodes.first), isNotNull);
        expect(phone.library.stateOf(episodes.first).positionMs, 120000);
        expect(phone.api.liveStateRequests.length, greaterThan(1));
      } finally {
        if (!releaseLive.isCompleted) releaseLive.complete();
        if (!releaseDb.isCompleted) releaseDb.complete();
        // close() would wait for a stuck sync forever.
        phone.sync.dispose();
        phone.library.dispose();
        await phone.db.close();
      }
    },
  );

  test(
    'network recovery retries a pull that fails afterwards at once',
    () async {
      settings.liveUpdates = false;
      final network = StreamController<bool>.broadcast(sync: true);
      final phone = await open(networkUp: network.stream);
      try {
        await phone.loginAndStart('phone');
        final failing = Completer<void>();
        phone.api.beforeStateReply = () => failing.future;
        foreground(phone);
        await settle();
        final calls = phone.api.stateCalls;
        network.add(true);
        phone.api.beforeStateReply = null;
        failing.completeError(OfflineException('old connection closed'));
        await phone.sync.whenIdle();
        expect(phone.api.stateCalls, calls + 1);
        expect(phone.sync.retryScheduled, isFalse);
      } finally {
        await phone.close();
        await network.close();
      }
    },
  );

  test(
    'network recovery retries a live wait that fails afterwards at once',
    () async {
      final network = StreamController<bool>.broadcast(sync: true);
      final phone = await open(networkUp: network.stream);
      try {
        await phone.loginAndStart('phone');
        server.push([sample(episodes.first, 120000)], null);
        final failing = Completer<void>();
        phone.api.beforeLiveStateReply = () => failing.future;
        foreground(phone);
        await settle();
        final calls = phone.api.liveStateRequests.length;
        network.add(true);
        phone.api.beforeLiveStateReply = null;
        failing.completeError(OfflineException('old connection closed'));
        await settle();
        expect(phone.api.liveStateRequests, hasLength(calls + 1));
      } finally {
        await phone.close();
        await network.close();
      }
    },
  );

  testWidgets('an older server is probed once per foreground visit', (
    tester,
  ) async {
    final phone = await open();
    server.supportsStateWait = false;
    final calls = phone.api.liveStateRequests;
    final extraReply = Completer<void>();
    var expectedReplies = 1;
    var replies = 0;
    phone.api.beforeLiveStateReply = () async {
      if (++replies > expectedReplies) await extraReply.future;
    };
    try {
      await phone.loginAndStart('phone');
      foreground(phone);
      await phone.sync.whenIdle();
      expect(calls, hasLength(1));
      settings.liveUpdates = false;
      settings.liveUpdates = true;
      await tester.pump(const Duration(minutes: 1));
      expect(calls, hasLength(1));
      expectedReplies++;
      background(phone);
      foreground(phone);
      await phone.sync.whenIdle();
      expect(calls, hasLength(2));
    } finally {
      extraReply.complete();
      await phone.close();
    }
  });

  testWidgets('live errors back off independently and a 401 ends the session', (
    tester,
  ) async {
    settings.liveUpdates = false;
    final phone = await open();
    final calls = phone.api.liveStateRequests;
    try {
      await phone.loginAndStart('phone');
      foreground(phone);
      await phone.sync.whenIdle();
      final status = phone.sync.status.value;
      phone.api.online = false;
      settings.liveUpdates = true;
      await tester.pump(const Duration(seconds: 4));
      expect(calls, hasLength(1));
      expect(phone.sync.status.value, same(status));
      phone.api.online = true;
      phone.api.statusOverride = 503;
      await tester.pump(const Duration(seconds: 1));
      expect(calls, hasLength(2));
      await tester.pump(const Duration(seconds: 9));
      expect(calls, hasLength(2));
      expect(phone.sync.status.value, same(status));
      phone.api.statusOverride = 401;
      await tester.pump(const Duration(seconds: 1));
      expect(calls, hasLength(3));
      expect(phone.sync.isLoggedIn, isFalse);
      expect(phone.sync.status.value.phase, SyncPhase.loggedOut);
    } finally {
      await phone.close();
    }
  });

  testWidgets('live replies report a clock difference', (tester) async {
    final deviceClock = TestClock();
    final phone = await open(deviceClock: deviceClock);
    try {
      await phone.loginAndStart('phone');
      foreground(phone);
      await phone.sync.whenIdle();
      deviceClock.advance(const Duration(minutes: 6, seconds: 30));
      final id = episodes.first;
      server.push([sample(id, 120000)], null);
      await tester.pump();
      expect(phone.library.stateOf(id).positionMs, 120000);
      expect(
        phone.sync.status.value.clockSkewWarning,
        deviceClock.now.difference(clock.now),
      );

      final status = phone.sync.status.value;
      server.push([sample(id, 125000)], null);
      await tester.pump();
      expect(phone.library.stateOf(id).positionMs, 125000);
      expect(phone.sync.status.value, same(status));
    } finally {
      await phone.close();
    }
  });

  test(
    'network recovery retries failed requests at once and keeps a running wait',
    () async {
      final network = StreamController<bool>.broadcast(sync: true);
      final phone = await open(networkUp: network.stream);
      try {
        await phone.loginAndStart('phone');
        final pulls = phone.api.stateCalls;
        phone.api.online = false;
        foreground(phone);
        await phone.sync.whenIdle();
        expect(phone.sync.retryScheduled, isTrue);
        expect(phone.library.pendingCount, 0);
        expect(phone.api.liveStateRequests, hasLength(1));

        phone.api.online = true;
        network.add(true);
        await phone.sync.whenIdle();
        expect(phone.api.stateCalls, pulls + 1);
        expect(phone.api.liveStateRequests, hasLength(2));
        expect(phone.sync.retryScheduled, isFalse);
        expect(phone.sync.status.value.phase, SyncPhase.idle);

        final running = phone.api.liveStateRequests.last.abort!;
        network.add(true);
        await settle();
        expect(running.isCompleted, isFalse);
        expect(phone.api.liveStateRequests, hasLength(2));
      } finally {
        await phone.close();
        await network.close();
      }
    },
  );

  testWidgets(
    'quiet positions are saved and notify 60 seconds after the last change',
    (tester) async {
      final phone = await open();
      try {
        final [older, recent, _] = episodes;
        server.push([sample(older, 120000), sample(recent, 120000)], null);
        await phone.loginAndStart('phone');
        foreground(phone);
        await phone.sync.whenIdle();
        var notifications = 0;
        phone.library.addListener(() => notifications++);

        server.push([sample(older, 125000), sample(recent, 125000)], null);
        await tester.pump();
        final saved = (await phone.store.load()).states;
        expect(saved.map((item) => item.positionMs), [125000, 125000]);
        expect(phone.library.inProgress.map((episode) => episode.id), [
          recent,
          older,
        ]);
        expect(notifications, 0);
        await tester.pump(const Duration(seconds: 30));
        server.push([sample(recent, 130000)], null);
        await tester.pump();
        await tester.pump(const Duration(seconds: 59));
        expect(notifications, 0);
        await tester.pump(const Duration(seconds: 1));
        expect(notifications, 1);
        expect(phone.library.stateOf(recent).positionMs, 130000);
        server.push([sample(recent, 135000)], null);
        await tester.pump();
        expect(notifications, 1);
      } finally {
        await phone.close();
      }
    },
  );

  testWidgets('visible changes and regular pulls notify immediately', (
    tester,
  ) async {
    final phone = await open();
    try {
      final [older, recent, fresh] = episodes;
      server.push([sample(older, 120000), sample(recent, 120000)], null);
      await phone.loginAndStart('phone');
      foreground(phone);
      await phone.sync.whenIdle();
      var notifications = 0;
      phone.library.addListener(() => notifications++);

      server.push([sample(recent, 125000)], null);
      await tester.pump();
      expect(notifications, 0);
      for (final state in [
        sample(fresh, 5000),
        sample(fresh, 10000),
        sample(older, 125000),
        sample(older, 130000, duration: 500000),
        sample(older, 9000, duration: 500000, status: EpisodeStatus.dismissed),
        sample(older, 9000, duration: 500000),
      ]) {
        final before = notifications;
        server.push([state], null);
        await tester.pump();
        expect(notifications, before + 1, reason: '${state.toJson()}');
      }
      server.push([], QueueState(episodeIds: [fresh], updatedAt: clock.now));
      await tester.pump();
      expect(notifications, 7);
      await tester.pump(const Duration(seconds: 60));
      expect(notifications, 7);

      server.push([sample(fresh, 70000)], null);
      await tester.pump();
      expect(notifications, 7);
      await phone.sync.syncNow();
      expect(notifications, 8);

      server.push([sample(fresh, 75000)], null);
      await tester.pump();
      expect(notifications, 8);
      await phone.sync.freshStateBeforePlay(fresh);
      expect(notifications, 9);

      server.push([sample(fresh, 80000)], null);
      await tester.pump();
      expect(notifications, 9);
      await phone.sync.stop();
      await phone.library.clear(server.serverId);
      expect(notifications, 10);
      await tester.pump(const Duration(seconds: 60));
      expect(notifications, 10);
    } finally {
      await phone.close();
    }
  });
}

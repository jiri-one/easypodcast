import 'dart:async';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/data/local_store.dart';
import 'package:easypodcast/platform/android_platform.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const empty = WatchEpisodes(picked: [], downloaded: []);
  late FakeServer server;
  late Device phone;
  late int id;
  late int other;
  late List<MethodCall> messages;

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    server = FakeServer(TestClock())
      ..addPodcast(1, 'Garden Talk')
      ..watch = empty;
    [id, other] = server.addEpisodes(1, 2);
    phone = await Device.open(
      server,
      db: await LocalStore.open(
        databaseFactoryFfiNoIsolate,
        inMemoryDatabasePath,
      ),
      initialBackoff: const Duration(minutes: 1),
    );
    messages = [];
    messenger.setMockMethodCallHandler(watchChannel, (call) async {
      messages.add(call);
      return null;
    });
  });

  tearDown(() async {
    await phone.close();
    messenger.setMockMethodCallHandler(watchChannel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  Future<void> reopen({bool online = false}) async {
    await phone.sync.stop();
    phone.sync.dispose();
    phone.library.dispose();
    phone = await Device.open(server, db: phone.db);
    phone.api.online = online;
    await phone.sync.start();
    await phone.sync.whenIdle();
  }

  test(
    'picks keep their order and the latest report survives an offline start',
    () async {
      server.watch = WatchEpisodes(picked: [other], downloaded: [id, other]);
      await phone.loginAndStart('phone');
      await reopen();
      expect(phone.library.watch!.picked, [other]);
      phone.api.online = true;
      await phone.library.setPickedForWatch(id, true);
      await phone.library.setPickedForWatch(other, true);
      expect(phone.library.watch!.picked, [other, id]);
      expect(server.watch!.picked, [other, id]);
      expect(phone.library.hasPending, isFalse);
      expect(phone.api.pushCalls, 0);
      await reopen();
      expect(phone.library.watch!.picked, [other, id]);
      expect(phone.library.watch!.downloaded, [id, other]);
      phone.api.online = true;
      await phone.library.setPickedForWatch(other, false);
      expect(phone.library.watch!.picked, [id]);
      expect(phone.library.watch!.downloaded, [id, other]);
      expect(server.watch!.picked, [id]);
    },
  );

  test(
    'a null report clears cached picks, including after a restart',
    () async {
      server.watch = WatchEpisodes(picked: [id], downloaded: []);
      await phone.loginAndStart('phone');
      expect(phone.library.watch, isNotNull);
      server.watch = null;
      await phone.sync.syncNow();
      expect(phone.library.watch, isNull);
      await expectLater(
        phone.library.setPickedForWatch(id, true),
        throwsA(isA<OfflineException>()),
      );
      await reopen();
      expect(phone.library.watch, isNull);
    },
  );

  test('an update from an app without the watch fetches it at once', () async {
    server.watch = WatchEpisodes(picked: [id], downloaded: []);
    await phone.loginAndStart('phone');
    final validator = phone.store.meta(MetaKey.stateEtag);
    await phone.store.setWatch(null);
    await phone.store.setMeta('state_etag', validator);
    await reopen(online: true);
    expect(phone.library.watch!.picked, [id]);
  });

  for (final revoked in [false, true]) {
    test(
      '${revoked ? 'revocation' : 'sign-out'} forgets picks and a new login fetches them again',
      () async {
        server.watch = WatchEpisodes(picked: [id], downloaded: []);
        await phone.loginAndStart('phone');
        expect(phone.library.watch, isNotNull);
        if (revoked) {
          phone.api.statusOverride = 401;
          await phone.sync.syncNow();
          phone.api.statusOverride = null;
        } else {
          await phone.sync.logout();
        }
        expect(phone.library.watch, isNull);
        expect(phone.store.meta(MetaKey.watch), isNull);
        expect(phone.store.meta(MetaKey.stateEtag), isNull);
        await phone.login('again');
        await phone.sync.whenIdle();
        expect(phone.library.watch!.picked, [id]);
      },
    );
  }

  test('disconnecting keeps the library without the watch', () async {
    server.watch = WatchEpisodes(picked: [id], downloaded: [other]);
    await phone.loginAndStart('phone');
    await phone.sync.useWithoutServer();
    expect(phone.library.episode(id), isNotNull);
    expect(phone.library.watch, isNull);
    expect(phone.store.meta(MetaKey.watch), isNull);
    await expectLater(
      phone.sync.api.setPickedForWatch(id, true),
      throwsA(isA<OfflineException>()),
    );
    await reopen();
    expect(phone.sync.isLocal, isTrue);
    expect(phone.library.watch, isNull);
  });

  test('a different server cannot inherit the old watch', () async {
    server.watch = WatchEpisodes(picked: [id], downloaded: [id]);
    await phone.loginAndStart('phone');
    await phone.sync.stop();
    server.serverId = 'c0d34edc-7929-4bab-964b-de392c7d519a';
    await phone.login('again');
    expect(phone.library.watch, isNull);
    expect(phone.store.meta(MetaKey.watch), isNull);
  });

  test('a late command cannot bring the watch back after sign-out', () async {
    await phone.loginAndStart('phone');
    final reply = Completer<void>();
    phone.api.beforeWatchReply = () => reply.future;
    final pick = phone.library.setPickedForWatch(id, true);
    await phone.sync.logout();
    reply.complete();
    await expectLater(pick, throwsA(isA<ApiException>()));
    expect(phone.library.watch, isNull);
    expect(phone.store.meta(MetaKey.watch), isNull);
    expect(messages, isEmpty);
  });

  test('an offline or rejected pick leaves a finished episode alone', () async {
    await phone.loginAndStart('phone');
    await phone.library.markPlayed(id);
    await phone.sync.whenIdle();
    final before = phone.library.stateOf(id);
    phone.api.online = false;
    await expectLater(
      phone.library.setPickedForWatch(id, true),
      throwsA(isA<OfflineException>()),
    );
    phone.api.online = true;
    phone.api.statusOverride = 503;
    await expectLater(
      phone.library.setPickedForWatch(id, true),
      throwsA(isA<ApiException>()),
    );
    expect(phone.library.watch!.picked, isEmpty);
    expect(phone.library.stateOf(id), same(before));
    expect(phone.library.pendingCount, 0);
    expect(server.watch!.picked, isEmpty);
    expect(messages, isEmpty);
  });

  test('finishing a pick ends it even with live changes off', () async {
    server.watch = WatchEpisodes(picked: [id, other], downloaded: [id]);
    await phone.loginAndStart('phone');
    await phone.library.markPlayed(id);
    await phone.sync.whenIdle();
    expect(phone.library.watch!.picked, [other]);
    await phone.library.markNew(id);
    await phone.sync.whenIdle();
    expect(phone.library.watch!.picked, [other]);
  });

  test('a remote undo can restore the state from before the pick', () async {
    await phone.loginAndStart('phone');
    await phone.library.setPickedForWatch(id, true);
    server.watch = empty;
    await phone.sync.syncNow();
    expect(phone.library.watch!.picked, isEmpty);
  });

  for (final status in [EpisodeStatus.played, EpisodeStatus.dismissed]) {
    test('picking a ${status.name} episode starts it again', () async {
      server.push([
        EpisodeState(
          episodeId: id,
          positionMs: 20500,
          status: status,
          updatedAt: server.clock(),
        ),
      ], null);
      await phone.loginAndStart('phone');
      final reply = Completer<void>();
      phone.api.beforeWatchReply = () => reply.future;
      final pick = phone.library.setPickedForWatch(id, true);
      await settle();
      expect(phone.library.stateOf(id).status, status);
      expect(phone.library.watch!.picked, isEmpty);
      expect(messages, isEmpty);
      reply.complete();
      await pick;
      expect(phone.library.watch!.picked, [id]);
      expect(phone.library.stateOf(id).positionMs, 0);
      expect(phone.library.stateOf(id).isNew, isTrue);
      await phone.sync.whenIdle();
      expect(server.watch!.picked, [id]);
      expect(server.states[id]!.isNew, isTrue);
      expect(messages.single.method, 'refreshWatch');
    });
  }

  test('an end that was not sent before the pick does not undo it', () async {
    await phone.loginAndStart('phone');
    phone.api.beforePush = () async => throw OfflineException();
    await phone.library.markPlayed(id);
    await phone.sync.whenIdle();
    await phone.library.setPickedForWatch(id, true);
    phone.api.beforePush = null;
    await phone.sync.syncNow();
    expect(phone.library.hasPending, isFalse);
    expect(phone.library.watch!.picked, [id]);
    expect(server.watch!.picked, [id]);
    expect(server.states[id]!.isNew, isTrue);
  });

  test('an end on its way to the server does not undo the pick', () async {
    await phone.loginAndStart('phone');
    final started = Completer<void>();
    final held = Completer<void>();
    phone.api.beforePush = () {
      started.complete();
      return held.future;
    };
    await phone.library.markPlayed(id);
    await started.future;
    phone.api.beforePush = null;
    Timer(const Duration(milliseconds: 100), held.complete);
    await phone.library.setPickedForWatch(id, true);
    await phone.sync.syncNow();
    expect(phone.library.watch!.picked, [id]);
    expect(server.watch!.picked, [id]);
    expect(server.states[id]!.isNew, isTrue);
  });

  test('picking an episode restarted elsewhere keeps its position', () async {
    void push(EpisodeStatus status, int positionMs) => server.push([
      EpisodeState(
        episodeId: id,
        positionMs: positionMs,
        status: status,
        updatedAt: server.clock(),
      ),
    ], null);
    push(EpisodeStatus.played, 0);
    await phone.loginAndStart('phone');
    server.clock.advance(const Duration(minutes: 10));
    push(EpisodeStatus.none, 600000);
    server.clock.advance(const Duration(minutes: 5));
    expect(phone.library.stateOf(id).isPlayed, isTrue);
    await phone.library.setPickedForWatch(id, true);
    await phone.sync.syncNow();
    expect(server.states[id]!.positionMs, 600000);
    expect(phone.library.stateOf(id).positionMs, 600000);
    expect(server.watch!.picked, [id]);
  });

  test('screens hear about a pick and about the watch going away', () async {
    await phone.loginAndStart('phone');
    final heard = <List<int>?>[];
    phone.library.addListener(() => heard.add(phone.library.watch?.picked));
    await phone.library.setPickedForWatch(id, true);
    expect(heard, [
      [id],
    ]);
    await phone.library.forgetWatch();
    expect(heard, [
      [id],
      null,
    ]);
  });

  test(
    'a late pull loses to the command and its other changes are fetched again',
    () async {
      await phone.loginAndStart('phone');
      server.watch = WatchEpisodes(picked: [other], downloaded: [other]);
      final started = Completer<void>();
      final reply = Completer<void>();
      phone.api.beforeStateReply = () {
        started.complete();
        return reply.future;
      };
      final pull = phone.sync.syncNow();
      await started.future;
      phone.api.beforeStateReply = null;
      await phone.library.setPickedForWatch(id, true);
      expect(phone.library.watch!.picked, [id]);
      reply.complete();
      await pull;
      expect(phone.library.watch!.picked, [other, id]);
      expect(phone.library.watch!.downloaded, [other]);
    },
  );

  test('remote picks and each successful command wake Android, other replies do not', () async {
    await phone.loginAndStart('phone');
    expect(messages, isEmpty);
    server.watch = WatchEpisodes(picked: [id, other], downloaded: []);
    await phone.sync.syncNow();
    expect(messages.single.method, 'refreshWatch');
    expect(messages.single.arguments, isNull);
    await phone.sync.syncNow();
    server.watch = WatchEpisodes(picked: [id, other], downloaded: [id]);
    await phone.sync.syncNow();
    expect(messages, hasLength(1));
    server.watch = WatchEpisodes(picked: [other, id], downloaded: [id]);
    await phone.sync.syncNow();
    expect(messages, hasLength(2));
    await phone.library.setPickedForWatch(id, true);
    await phone.library.setPickedForWatch(id, false);
    await phone.library.setPickedForWatch(id, true);
    expect(messages, hasLength(5));
  });

  test('Linux can pick and receive picks without the phone channel', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    server.watch = WatchEpisodes(picked: [id], downloaded: []);
    await phone.loginAndStart('pc');
    await phone.library.setPickedForWatch(other, true);
    expect(phone.library.watch!.picked, [id, other]);
    expect(messages, isEmpty);
  });

  test(
    'a missing, failing or silent phone channel never holds up a command',
    () async {
      await phone.loginAndStart('phone');
      final reply = Completer<void>();
      try {
        for (final handler in [
          null,
          (MethodCall _) async => throw PlatformException(code: 'unavailable'),
          (MethodCall _) => reply.future,
        ]) {
          messenger.setMockMethodCallHandler(watchChannel, handler);
          await phone.library
              .setPickedForWatch(id, true)
              .timeout(const Duration(seconds: 2));
          expect(phone.library.watch!.picked, [id]);
          await phone.library
              .setPickedForWatch(id, false)
              .timeout(const Duration(seconds: 2));
          expect(phone.library.watch!.picked, isEmpty);
        }
      } finally {
        reply.complete();
      }
    },
  );
}

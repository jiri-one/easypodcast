import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_server.dart';
import 'silent_player.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);

  for (final action in ['pause', 'seek', 'completion']) {
    test(
      '$action sends through an offline retry wait before another device resumes',
      () async {
        final clock = TestClock();
        final server = FakeServer(clock)..addPodcast(1, 'Garden Talk');
        final id = server.addEpisodes(1, 1).single;
        const retry = Duration(seconds: 30);
        final phone = await Device.open(
          server,
          initialBackoff: retry,
          maxBackoff: retry,
        );
        addTearDown(phone.close);
        await phone.loginAndStart('phone');
        final pc = await Device.open(server);
        addTearDown(pc.close);
        await pc.loginAndStart('pc');
        final engine = SilentEngine();
        final player = await openSilentPlayer(
          engine,
          phone.library,
          phone.sync,
          clock: clock.call,
        );

        await player.play(id);
        phone.api.online = false;
        await phone.library.recordPosition(id, const Duration(minutes: 20));
        await phone.sync.whenIdle();
        expect(phone.sync.currentBackoff, retry);
        phone.api.online = true;
        clock.advance(const Duration(minutes: 14));
        const position = Duration(minutes: 34);
        final sent = Completer<void>();
        phone.api.transformPushResult = (result) {
          if (!sent.isCompleted) sent.complete();
          return result;
        };
        switch (action) {
          case 'pause':
            engine.position = position;
            await player.pause();
          case 'seek':
            await player.seekTo(position);
          case 'completion':
            engine.complete();
        }
        await sent.future.timeout(const Duration(seconds: 2));
        await phone.sync.whenIdle();
        await pc.sync.freshStateBeforePlay(id);
        final received = pc.library.stateOf(id);
        expect(received.updatedAt, clock.now);
        expect(received.isPlayed, action == 'completion');
        expect(
          received.positionMs,
          action == 'completion' ? 0 : position.inMilliseconds,
        );
      },
    );
  }
}

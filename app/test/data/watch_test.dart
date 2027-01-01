import 'dart:async';
import 'dart:convert';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/sync.dart';
import 'package:easypodcast/data/local_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(sqfliteFfiInit);
  const channel = MethodChannel('one.jiri.easypodcast/watch');
  const watch = {'id': 'w1', 'name': 'Hodinky Jiřího'};
  const url = 'https://podcasts.example.test';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Device phone;
  late FakeServer server;
  late List<MethodCall> calls;
  late Future<bool> Function() confirm;

  setUp(() async {
    server = FakeServer(TestClock());
    phone = await Device.open(server);
    await phone.login('phone');
    calls = [];
    confirm = () async => true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'hasWatch' => true,
        'reachableWatch' => watch,
        'sendSession' => await confirm(),
        _ => throw MissingPluginException(),
      };
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    await phone.close();
  });

  void expectPhoneSession() {
    expect(phone.sync.isLoggedIn, isTrue);
    expect(phone.api.token, 'token-phone');
    expect(phone.store.meta(MetaKey.token), 'token-phone');
  }

  void expectRevoked() {
    expect(phone.api.revokedDevices, [
      (url: url, token: 'added-1', timeout: const Duration(seconds: 2)),
    ]);
    expectPhoneSession();
  }

  test('only a signed-in Android phone asks about a watch', () async {
    expect(await phone.sync.hasWatch(), isTrue);
    expect(calls.single.method, 'hasWatch');
    calls.clear();
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      expect(await phone.sync.hasWatch(), isFalse);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
    await phone.sync.logout();
    expect(await phone.sync.hasWatch(), isFalse);
    await phone.sync.useWithoutServer();
    expect(phone.sync.isLoggedIn, isTrue);
    expect(await phone.sync.hasWatch(), isFalse);
    expect(calls, isEmpty);
  });

  test(
    'missing Play services or a missing channel hide watch sign-in',
    () async {
      messenger.setMockMethodCallHandler(channel, (_) async {
        throw PlatformException(code: 'unavailable');
      });
      expect(await phone.sync.hasWatch(), isFalse);
      messenger.setMockMethodCallHandler(channel, null);
      expect(await phone.sync.hasWatch(), isFalse);
    },
  );

  test('the reachable watch gets only its own session in UTF-8 JSON', () async {
    server.serverId = 'c0d34edc-7929-4bab-964b-de392c7d519a';
    await phone.sync.signInWatch();
    expect(calls.map((call) => call.method), ['reachableWatch', 'sendSession']);
    expect(phone.api.addedDevices, [watch['name']]);
    final args = calls.last.arguments as Map;
    expect(args['id'], watch['id']);
    expect(jsonDecode(utf8.decode(args['session'] as Uint8List)), {
      'server_url': url,
      'token': 'added-1',
      'server_id': server.serverId,
    });
    expect(phone.api.revokedDevices, isEmpty);
    expectPhoneSession();
  });

  test('no reachable watch means no new device', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    await expectLater(phone.sync.signInWatch(), throwsA(isA<WatchNotNearby>()));
    expect(calls.single.method, 'reachableWatch');
    expect(phone.api.addedDevices, isEmpty);
    expect(phone.api.revokedDevices, isEmpty);
    expectPhoneSession();
  });

  test('discovery cannot add a device to a later sign-in', () async {
    messenger.setMockMethodCallHandler(channel, (_) async {
      await phone.login('replacement');
      return watch;
    });
    await expectLater(phone.sync.signInWatch(), throwsStateError);
    expect(phone.api.addedDevices, isEmpty);
    expect(phone.api.token, 'token-replacement');
  });

  test('an older server stops the handover before sending a session', () async {
    phone.api.statusOverride = 404;
    await expectLater(
      phone.sync.signInWatch(),
      throwsA(isA<ApiException>().having((e) => e.statusCode, 'status', 404)),
    );
    expect(calls.single.method, 'reachableWatch');
    expect(phone.api.revokedDevices, isEmpty);
    expectPhoneSession();
  });

  test('a negative reply revokes just the new token', () async {
    confirm = () async => false;
    await expectLater(phone.sync.signInWatch(), throwsStateError);
    expectRevoked();
  });

  test('a channel error survives a failed revocation', () async {
    confirm = () async {
      phone.api.statusOverride = 401;
      throw PlatformException(code: 'lost');
    };
    await expectLater(
      phone.sync.signInWatch(),
      throwsA(isA<PlatformException>().having((e) => e.code, 'code', 'lost')),
    );
    expectRevoked();
  });

  testWidgets('a reply after 15 seconds is too late', (tester) async {
    final reply = Completer<bool>();
    confirm = () => reply.future;
    final signingIn = expectLater(
      phone.sync.signInWatch(),
      throwsA(isA<TimeoutException>()),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 14999));
    expect(phone.api.revokedDevices, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    expectRevoked();
    reply.complete(true);
    await tester.pump();
    await signingIn;
    expectRevoked();
  });
}

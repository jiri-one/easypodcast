import 'dart:io';

import 'package:easypodcast/data/local_store.dart';
import 'package:easypodcast/mcp/errors.dart';
import 'package:easypodcast/mcp/linux.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(sqfliteFfiInit);
  late Directory directory;
  late File database;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('podcast-mcp-session-');
    addTearDown(() => directory.delete(recursive: true));
    database = File(path.join(directory.path, 'easypodcast.db'));
  });

  Future<void> create({String? url, String? token}) async {
    final db = await LocalStore.open(databaseFactoryFfi, database.path);
    try {
      final store = LocalStore(db);
      await store.setMeta(MetaKey.serverUrl, url);
      await store.setMeta(MetaKey.token, token);
      await store.setMeta(MetaKey.deviceName, 'Synthetic desktop');
    } finally {
      await db.close();
    }
  }

  test(
    'use absolute XDG_DATA_HOME and fall back to the desktop home folder',
    () {
      for (final xdg in [null, '', 'relative']) {
        expect(
          desktopDirectory({'HOME': directory.path, 'XDG_DATA_HOME': ?xdg}),
          path.join(directory.path, '.local', 'share', 'one.jiri.easypodcast'),
        );
      }
      expect(
        desktopDirectory({'XDG_DATA_HOME': directory.path}),
        path.join(directory.path, 'one.jiri.easypodcast'),
      );
    },
  );

  test(
    'read the desktop session without changing file bytes or mtime',
    () async {
      await create(
        url: 'https://podcasts.example.test/api/',
        token: 'synthetic-desktop-token',
      );
      final bytes = database.readAsBytesSync();
      final mtime = database.lastModifiedSync();
      expect(readDesktopSession(directory.path), (
        serverUrl: 'https://podcasts.example.test',
        token: 'synthetic-desktop-token',
      ));
      expect(database.readAsBytesSync(), bytes);
      expect(database.lastModifiedSync(), mtime);
      expect(directory.listSync().map((file) => file.path), [database.path]);
    },
  );

  test(
    'a local library takes precedence over saved server credentials',
    () async {
      await create(
        url: 'https://example.invalid',
        token: 'synthetic-desktop-token',
      );
      final db = await LocalStore.open(databaseFactoryFfi, database.path);
      await LocalStore(db).setMeta(MetaKey.localMode, '1');
      await db.close();
      final bytes = database.readAsBytesSync();
      expect(
        () => readDesktopSession(directory.path),
        throwsA(
          isA<ToolFailure>().having((e) => e.toJson(), 'local mode', {
            'code': 'account',
            'message': 'EasyPodcast on this computer runs without a server. These tools need one.',
          }),
        ),
      );
      expect(database.readAsBytesSync(), bytes);
    },
  );

  test('a missing database or session field returns account without creating the file', () async {
    void expectAccount() => expect(
      () => readDesktopSession(directory.path),
      throwsA(
        isA<ToolFailure>().having(
          (failure) => failure.toJson(),
          'account error',
          {
            'code': 'account',
            'message': 'Sign in to EasyPodcast on this computer first.',
          },
        ),
      ),
    );
    expectAccount();
    expect(database.existsSync(), isFalse);
    await create(token: 'synthetic-desktop-token');
    expectAccount();
    await create(url: 'https://podcasts.example.test');
    expectAccount();
  });

  test(
    'MCP sources use Flutter-free imports and only read the desktop database',
    () {
      final sources = [
        for (final directory in ['lib/mcp', 'bin'])
          ...Directory(directory)
              .listSync()
              .whereType<File>()
              .where((f) => f.path.endsWith('.dart')),
      ];
      final banned = RegExp(
        r'package:flutter(?:/|_)|dart:ui|(?:^|/)(?:library|sync|settings|player|downloads|services|sqflite_library|default_sync_service|data_layer|local_store)\.dart$',
      );
      final directive = RegExp(
        r'''(?:import|export|part)\s+['"]([^'"]+)['"]''',
      );
      for (final source in sources) {
        final contents = source.readAsStringSync();
        for (final match in directive.allMatches(contents)) {
          expect(banned.hasMatch(match[1]!), isFalse, reason: source.path);
        }
        if (source.path != 'lib/mcp/linux.dart') {
          expect(
            contents.contains('easypodcast.db'),
            isFalse,
            reason: source.path,
          );
        }
      }
      expect(
        File('lib/mcp/linux.dart').readAsStringSync(),
        contains('mode: OpenMode.readOnly'),
      );
    },
  );
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easypodcast/data/local_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<String> serve(void Function(HttpRequest) handle) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(handle);
  return 'http://127.0.0.1:${server.port}';
}

void send(HttpRequest request, String body) {
  request.response.add(utf8.encode(body));
  request.response.close();
}

Future<String> refusedUrl() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final url = 'http://127.0.0.1:${server.port}';
  await server.close(force: true);
  return url;
}

String feed([
  String items = '<item><title>Čaj</title><enclosure url="/a"/></item>',
]) =>
    '<rss xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel><title>Studio</title>$items</channel></rss>';

Future<void> until(FutureOr<bool> Function() ready) async {
  while (!await ready()) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<LocalStore> openTestStore({
  DatabaseFactory? factory,
  bool local = true,
}) async {
  final store = LocalStore(
    await LocalStore.open(factory ?? databaseFactoryFfi, inMemoryDatabasePath),
  );
  if (local) await store.clearLibrary('device', local: true);
  return store;
}

Future<Map<String, Object?>> dump(Database db) async => {
  for (final row in await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type = 'table'",
  ))
    row['name'] as String: await db.query(
      row['name'] as String,
      orderBy: 'rowid',
    ),
};

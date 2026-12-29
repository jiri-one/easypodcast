import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:easypodcast/data/data_layer.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _leaveInTransaction((String, SendPort) args) async {
  final (path, ready) = args;
  final db = await openLibraryDatabase(path);
  await db.insert('meta', {'key': 'saved', 'value': ''});
  await db.transaction((txn) async {
    await txn.insert('meta', {'key': 'half', 'value': ''});
    ready.send(null);
    await Completer<void>().future;
  });
}

void main() {
  test('a new engine frees the library of a destroyed one', () async {
    final directory = await Directory.systemTemp.createTemp('easypodcast-');
    addTearDown(() => directory.delete(recursive: true));
    final path = '${directory.path}/easypodcast.db';
    final ready = ReceivePort();
    final gone = ReceivePort();
    final engine = await Isolate.spawn(_leaveInTransaction, (
      path,
      ready.sendPort,
    ), onExit: gone.sendPort);
    await ready.first;
    engine.kill(priority: Isolate.immediate);
    await gone.first;

    final db = await openLibraryDatabase(path);
    addTearDown(db.close);
    await db.insert('meta', {'key': 'next', 'value': ''});
    expect((await db.query('meta')).map((row) => row['key']), [
      'saved',
      'next',
    ]);
  });

  test('the data folder becomes private on Linux', () async {
    final directory = await Directory.systemTemp.createTemp('easypodcast-');
    addTearDown(() => directory.delete(recursive: true));
    await Process.run('chmod', ['--', '750', directory.path]);
    expect(directory.statSync().modeString(), endsWith('rwxr-x---'));

    await protectDataDirectory(directory);

    expect(directory.statSync().modeString(), endsWith('rwx------'));
  }, skip: !Platform.isLinux);
}

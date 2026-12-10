import 'dart:io';

import 'package:easypodcast/data/data_layer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the data folder becomes private on Linux', () async {
    final directory = await Directory.systemTemp.createTemp('easypodcast-');
    addTearDown(() => directory.delete(recursive: true));
    await Process.run('chmod', ['--', '750', directory.path]);
    expect(directory.statSync().modeString(), endsWith('rwxr-x---'));

    await protectDataDirectory(directory);

    expect(directory.statSync().modeString(), endsWith('rwx------'));
  }, skip: !Platform.isLinux);
}

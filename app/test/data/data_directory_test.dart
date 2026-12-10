import 'dart:io';

import 'package:easypodcast/data/data_layer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the data folder becomes private on Linux', () async {
    final root = await Directory.systemTemp.createTemp('easypodcast-');
    addTearDown(() => root.delete(recursive: true));
    final existing = await Directory('${root.path}/existing').create();
    await Process.run('chmod', ['755', '--', existing.path]);
    expect(existing.statSync().modeString(), 'rwxr-xr-x');
    final missing = Directory('${root.path}/missing/data');

    await prepareDataDirectory(existing);
    await prepareDataDirectory(missing);

    expect(existing.statSync().modeString(), 'rwx------');
    expect(missing.statSync().modeString(), 'rwx------');
  }, skip: !Platform.isLinux);
}

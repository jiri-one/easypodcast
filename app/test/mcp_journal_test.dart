import 'dart:io';

import 'package:easypodcast/mcp/errors.dart';
import 'package:easypodcast/mcp/journal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

const _scope = '["https://podcasts.example.test","test-server"]';
const _step = ChangeStep(StepKind.showInNewEpisodes, 17, true, false);

void main() {
  late Directory directory;
  late String file;
  final time = DateTime.utc(2026, 11, 25, 12);

  setUp(() async {
    final temporary = await Directory.systemTemp.createTemp(
      'podcast-mcp-journal-',
    );
    addTearDown(() => temporary.delete(recursive: true));
    directory = Directory(path.join(temporary.path, 'mcp'));
    file = path.join(directory.path, 'journal.sqlite');
  });

  test('applied steps survive reopen and are scoped by server', () {
    final journal = ChangeJournal(file);
    final id = journal.begin(_scope, 'podcast_update', time, [_step]);
    journal.finish(id, [_step]);
    journal.close();
    final reopened = ChangeJournal(file);
    addTearDown(reopened.close);
    expect(reopened.get('other', id), isNull);
    expect(reopened.recent('other', 50), isEmpty);
    expect(reopened.get(_scope, id)!.steps.single.toJson(), _step.toJson());
    expect(reopened.recent(_scope, 1).single, {
      'changeId': id,
      'tool': 'podcast_update',
      'time': '2026-11-25T12:00:00.000Z',
      'state': 'applied',
      'summary': 'New episodes visibility',
    });
  });

  test('two connections see acknowledgments and reserve the original once', () {
    final first = ChangeJournal(file);
    addTearDown(first.close);
    final second = ChangeJournal(file);
    addTearDown(second.close);
    final id = first.begin(_scope, 'podcast_update', time, [_step]);
    first.finish(id, [_step]);
    expect(second.get(_scope, id)!.state, 'applied');
    final reserved = second.begin(_scope, 'change_undo', time, [
      _step,
    ], reverses: id);
    expect(first.get(_scope, id)!.reversedBy, reserved);
    expect(
      () => first.begin(_scope, 'change_undo', time, [_step], reverses: id),
      throwsA(
        isA<ToolFailure>().having((error) => error.code, 'code', 'conflict'),
      ),
    );
    expect(first.recent(_scope, 50).map((entry) => entry['changeId']), [
      reserved,
      id,
    ]);
    second.cancel(reserved);
    expect(first.get(_scope, id)!.reversedBy, isNull);
    final retried = first.begin(_scope, 'change_undo', time, [
      _step,
    ], reverses: id);
    first.finish(retried, [_step]);
    expect(second.recent(_scope, 1).single['reverses'], id);
  });

  test(
    'pending entries become uncertain on reopen and retain their reservation',
    () {
      final journal = ChangeJournal(file);
      final id = journal.begin(_scope, 'podcast_update', time, [_step]);
      journal.finish(id, [_step]);
      final pending = journal.begin(_scope, 'change_undo', time, [
        _step,
      ], reverses: id);
      journal.close();
      final reopened = ChangeJournal(file);
      addTearDown(reopened.close);
      expect(reopened.get(_scope, pending)!.state, 'uncertain');
      expect(reopened.get(_scope, id)!.reversedBy, pending);
    },
  );

  test('pruning keeps the newest 500 applied or uncertain entries', () {
    final journal = ChangeJournal(file);
    addTearDown(journal.close);
    final pending = journal.begin(_scope, 'podcast_update', time, [_step]);
    final ids = <int>[];
    for (var index = 0; index < 501; index++) {
      final id = journal.begin(_scope, 'podcast_update', time, [_step]);
      ids.add(id);
      if (index.isEven) {
        journal.uncertain(id);
      } else {
        journal.finish(id, [_step]);
      }
    }
    final cancelled = journal.begin(_scope, 'podcast_update', time, [_step]);
    journal.cancel(cancelled);
    final recent = journal.recent(_scope, 600);
    expect(recent.map((entry) => entry['changeId']), [
      ...ids.skip(1).toList().reversed,
      pending,
    ]);
    expect(journal.get(_scope, ids.first), isNull);
    expect(journal.get(_scope, cancelled), isNull);
  });

  test('symlinks in place of the mcp directory or journal are refused', () {
    final target = Directory(path.join(directory.parent.path, 'elsewhere'))
      ..createSync();
    Link(directory.path).createSync(target.path);
    expect(() => ChangeJournal(file), throwsA(isA<ToolFailure>()));
    Link(directory.path).deleteSync();
    directory.createSync();
    Link(file).createSync(path.join(target.path, 'journal.sqlite'));
    expect(() => ChangeJournal(file), throwsA(isA<ToolFailure>()));
    expect(target.listSync(), isEmpty);
  });

  test(
    'the mcp directory and journal are private on creation and reopen',
    () async {
      ChangeJournal(file).close();
      expect(directory.statSync().mode & 0xfff, 0x1c0);
      expect(File(file).statSync().mode & 0xfff, 0x180);
      expect(
        (await Process.run('chmod', ['0755', directory.path])).exitCode,
        0,
      );
      expect((await Process.run('chmod', ['0644', file])).exitCode, 0);
      ChangeJournal(file).close();
      expect(directory.statSync().mode & 0xfff, 0x1c0);
      expect(File(file).statSync().mode & 0xfff, 0x180);
    },
  );
}

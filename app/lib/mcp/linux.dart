import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';

import '../data/http_api_client.dart';
import 'errors.dart';

String desktopDirectory(Map<String, String> environment) {
  const appId = 'one.jiri.easypodcast';
  final xdg = environment['XDG_DATA_HOME'];
  if (xdg != null && path.isAbsolute(xdg)) return path.join(xdg, appId);
  final home = environment['HOME'];
  if (home == null || !path.isAbsolute(home)) {
    throw const ToolFailure(
      'storage',
      'Set HOME or XDG_DATA_HOME to an absolute path.',
    );
  }
  return path.join(home, '.local', 'share', appId);
}

({String serverUrl, String token}) readDesktopSession(String directory) {
  final file = File(path.join(directory, 'easypodcast.db'));
  if (!file.existsSync()) throw noAccount;
  final db = sqlite3.open(file.path, mode: OpenMode.readOnly);
  try {
    db.execute('PRAGMA busy_timeout = 2000');
    final meta = {
      for (final row in db.select(
        "SELECT key, value FROM meta WHERE key IN ('server_url', 'token', 'local_mode')",
      ))
        row['key'] as String: row['value'] as String?,
    };
    if (meta['local_mode'] == '1') {
      throw const ToolFailure(
        'account',
        'EasyPodcast on this computer runs without a server. These tools need one.',
      );
    }
    final serverUrl = HttpApiClient.normalizeServerUrl(
      meta['server_url'] ?? '',
    );
    final token = meta['token']?.trim();
    if (serverUrl.isEmpty || token == null || token.isEmpty) throw noAccount;
    return (serverUrl: serverUrl, token: token);
  } finally {
    db.close();
  }
}

void restrictFileCreation() => DynamicLibrary.process()
    .lookupFunction<Uint32 Function(Uint32), int Function(int)>('umask')(0x3f);

const _insecure = ToolFailure('storage', 'Could not secure the MCP journal.');

void secureJournalDirectory(String directory) {
  if (FileSystemEntity.typeSync(directory, followLinks: false) ==
      FileSystemEntityType.notFound) {
    Process.runSync('mkdir', ['-m', '700', '--', directory]);
  }
  if (FileSystemEntity.typeSync(directory, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw _insecure;
  }
  _setMode(directory, '700');
}

void secureJournalFiles(String database) {
  for (final file in [
    database,
    '$database-journal',
    '$database-wal',
    '$database-shm',
  ]) {
    final type = FileSystemEntity.typeSync(file, followLinks: false);
    if (type == FileSystemEntityType.notFound) continue;
    if (type != FileSystemEntityType.file) throw _insecure;
    _setMode(file, '600');
  }
}

void _setMode(String target, String octal) {
  const permissionBits = 0xfff;
  final mode = int.parse(octal, radix: 8);
  final before = FileStat.statSync(target);
  if (before.type == FileSystemEntityType.notFound ||
      before.mode & permissionBits == mode) {
    return;
  }
  // GNU chmod keeps a directory's setgid bit unless the mode has two leading zeros.
  Process.runSync('chmod', ['--', '00$octal', target]);
  final after = FileStat.statSync(target);
  if (after.type != FileSystemEntityType.notFound &&
      after.mode & permissionBits != mode) {
    throw _insecure;
  }
}

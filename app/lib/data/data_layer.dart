import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../core/library.dart';
import '../core/settings.dart';
import '../core/sync.dart';
import 'default_sync_service.dart';
import 'http_api_client.dart';
import 'local_api_client.dart';
import 'local_store.dart';
import 'sqflite_library.dart';

typedef DataLayer = ({Library library, SyncService sync});

Future<(LocalStore, SqfliteLibrary)> _openLibrary(HttpApiClient api) async {
  sqfliteFfiInit();
  final directory = await getApplicationSupportDirectory();
  await directory.create(recursive: true);
  await protectDataDirectory(directory);
  final db = await LocalStore.open(
    databaseFactoryFfi,
    p.join(directory.path, 'easypodcast.db'),
    // A read-only MCP session on Linux would create WAL files.
    wal: Platform.isAndroid,
  );
  final store = LocalStore(db);
  return (store, await SqfliteLibrary.open(store, api));
}

Future<(Settings, DataLayer)> openDataLayer() async {
  final api = HttpApiClient();
  final (settings, (store, library)) = await (
    Settings.load(),
    _openLibrary(api),
  ).wait;
  api
    ..serverUrl = store.meta(MetaKey.serverUrl) ?? ''
    ..token = store.meta(MetaKey.token);
  final sync = DefaultSyncService(
    api: api,
    library: library,
    store: store,
    settings: settings,
    localClient: () => LocalApiClient(
      store,
      settings: settings,
      network: Platform.isAndroid ? Connectivity().checkConnectivity : null,
    ),
    networkUp: Platform.isAndroid
        // Every change to a usable network counts, also Wi-Fi to mobile data.
        ? Connectivity().onConnectivityChanged
              .where((results) => !results.contains(ConnectivityResult.none))
              .map((_) => true)
        : null,
  );
  api.onUnauthorized = sync.handleUnauthorized;
  return (settings, (library: library, sync: sync));
}

/// Other local users must not read the device token in the database.
Future<void> protectDataDirectory(Directory directory) async {
  if (!Platform.isLinux) return;
  final stat = await directory.stat();
  if (stat.type == FileSystemEntityType.directory &&
      stat.modeString().endsWith('------')) {
    return;
  }
  try {
    await Process.run('chmod', ['--', '700', directory.path]);
  } on Exception {
    // Best effort; the app works without it.
  }
}

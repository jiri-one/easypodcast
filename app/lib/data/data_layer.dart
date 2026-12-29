import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart' show databaseFactorySqflitePlugin;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../core/api.dart';
import '../core/library.dart';
import '../core/settings.dart';
import '../core/sync.dart';
import 'default_sync_service.dart';
import 'http_api_client.dart';
import 'local_api_client.dart';
import 'local_store.dart';
import 'sqflite_library.dart';

class DataLayer {
  const DataLayer({required this.library, required this.sync});

  final Library library;
  final SyncService sync;
  ApiClient get api => sync.api;
}

Future<DataLayer> openDataLayer(Settings settings) async {
  final DatabaseFactory factory;
  if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
    factory = databaseFactorySqflitePlugin;
  } else {
    sqfliteFfiInit();
    factory = databaseFactoryFfi;
  }
  final directory = await getApplicationSupportDirectory();
  await directory.create(recursive: true);
  await protectDataDirectory(directory);
  final db = await LocalStore.open(
    factory,
    p.join(directory.path, 'easypodcast.db'),
  );
  final store = LocalStore(db);
  final api = HttpApiClient();
  final library = await SqfliteLibrary.open(store, api);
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
  return DataLayer(library: library, sync: sync);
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

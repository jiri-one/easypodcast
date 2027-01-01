import 'dart:async';

import 'package:flutter/foundation.dart';

import 'api.dart';
import 'downloads.dart';

class LibraryTransfer {
  LibraryTransfer({this.move = true, this.onProgress});

  final bool move;
  final void Function(int done, int total)? onProgress;
  final abort = Completer<void>();
  bool finishing = false;

  void cancel() {
    if (!finishing && !abort.isCompleted) abort.complete();
  }

  void check() {
    if (abort.isCompleted) throw const TransferCancelled();
  }
}

class TransferCancelled implements Exception {
  const TransferCancelled();
}

class TransferFailed implements Exception {
  const TransferFailed({this.unsupported = false, this.title});
  final bool unsupported;
  final String? title;
}

class BackupTooNew implements Exception {
  const BackupTooNew();
}

class WatchNotNearby implements Exception {
  const WatchNotNearby();
}

typedef ConfirmRestore = Future<bool> Function(DateTime created, int podcasts);

enum SyncPhase { loggedOut, idle, offline, error }

class SyncStatus {
  const SyncStatus({
    required this.phase,
    this.syncing = false,
    this.lastSuccess,
    this.pending = 0,
    this.error,
    this.clockSkewWarning,
  });

  final SyncPhase phase;
  final bool syncing;
  final DateTime? lastSuccess;

  /// Changes waiting to be sent.
  final int pending;
  final String? error;
  final Duration? clockSkewWarning;
}

abstract class SyncService {
  Future<void> Function()? stopPlayer;
  DownloadService? downloads;

  String get serverUrl;

  String get deviceName;

  ValueListenable<SyncStatus> get status;

  ApiClient get api;

  bool get isLocal;

  /// An active library can belong to a server or live only on this device.
  bool get isLoggedIn;

  Future<void> useWithoutServer();

  Future<Uint8List> saveBackup();

  Future<bool> restoreBackup(Uint8List bytes, ConfirmRestore confirm);

  Future<void> login({
    required String serverUrl,
    required String username,
    required String password,
    required String deviceName,
    LibraryTransfer? transfer,
  });

  Future<void> logout();

  /// What the last [lookForWatch] found.
  bool get hasWatch;

  Future<void> lookForWatch();

  Future<void> signInWatch();

  Future<void> start();

  Future<void> stop();

  Future<void> syncNow();

  Future<void> sendPending({Duration? timeout}) async {}

  /// Applies a newer server state of the episode before playback; gives up after about 2 s.
  Future<void> freshStateBeforePlay(int episodeId);

  /// The playing episode's position is never changed from outside.
  void setPlayingEpisode(int? episodeId);
}

import 'package:flutter/foundation.dart';

import 'package:easypodcast/core/api.dart';
import 'package:easypodcast/core/models.dart';
import 'package:easypodcast/core/sync.dart';

import 'demo_library.dart';

class DemoSyncService extends SyncService {
  DemoSyncService(this.api, this._library, {required bool loggedIn})
    : serverUrl = loggedIn ? 'https://podcast.example' : '',
      deviceName = loggedIn ? 'Demo' : '',
      _status = ValueNotifier(
        SyncStatus(
          phase: loggedIn ? SyncPhase.idle : SyncPhase.loggedOut,
          lastSuccess: loggedIn ? nowUtc() : null,
        ),
      );

  @override
  ApiClient api;
  int? loginErrorCode;
  Object? disconnectError;
  Future<void>? leavingServer;
  @override
  bool isLocal = false;
  @override
  Future<void> useWithoutServer() async {
    await leavingServer;
    if (disconnectError case final error?) throw error;
    isLocal = true;
    _setIdle();
  }

  @override
  Future<Uint8List> saveBackup() async => Uint8List(0);

  @override
  Future<bool> restoreBackup(Uint8List bytes, ConfirmRestore confirm) =>
      confirm(DateTime.utc(2026, 12, 1), _library.podcasts.length);

  final DemoLibrary _library;
  @override
  String serverUrl;
  @override
  String deviceName;
  final ValueNotifier<SyncStatus> _status;
  Future<void> Function(int id)? beforePlay;
  Future<void> Function(LibraryTransfer)? onTransfer;
  Future<bool> Function()? findWatch;
  Future<void> Function()? onSignInWatch;

  @override
  Future<bool> hasWatch() async =>
      !isLocal && isLoggedIn && (await findWatch?.call() ?? false);

  @override
  Future<void> signInWatch() async => onSignInWatch?.call();

  void setOffline() {
    _status.value = SyncStatus(
      phase: SyncPhase.offline,
      lastSuccess: _status.value.lastSuccess,
      pending: 1,
    );
  }

  @override
  ValueListenable<SyncStatus> get status => _status;

  @override
  bool get isLoggedIn => _status.value.phase != SyncPhase.loggedOut;

  @override
  Future<void> login({
    required String serverUrl,
    required String username,
    required String password,
    required String deviceName,
    LibraryTransfer? transfer,
  }) async {
    if (loginErrorCode case final int code) {
      throw ApiException(code, 'Demo login error');
    }
    if (transfer != null) await onTransfer?.call(transfer);
    transfer?.check();
    isLocal = false;
    this.serverUrl = serverUrl;
    this.deviceName = deviceName;
    _setIdle();
  }

  @override
  Future<void> logout() async {
    await leavingServer;
    _status.value = const SyncStatus(phase: SyncPhase.loggedOut);
  }

  @override
  Future<void> start() => syncNow();

  @override
  Future<void> stop() async {}

  @override
  Future<void> syncNow() async {
    if (isLoggedIn) _setIdle();
  }

  void _setIdle() {
    _status.value = SyncStatus(phase: SyncPhase.idle, lastSuccess: nowUtc());
  }

  @override
  Future<void> freshStateBeforePlay(int episodeId) async {
    await beforePlay?.call(episodeId);
  }

  @override
  void setPlayingEpisode(int? episodeId) {
    _library.playingEpisodeId = episodeId;
  }
}

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../core/services.dart';
import '../core/sync.dart';

class FeedRefresh extends ChangeNotifier with WidgetsBindingObserver {
  FeedRefresh(this.services) {
    WidgetsBinding.instance.addObserver(this);
  }

  final AppServices services;
  final _running = <int?>{};
  final _failed = <int?>{};
  int done = 0;
  int total = 0;
  bool _disposed = false;
  Timer? _poll;
  Completer<void>? _waiting;
  Completer<void>? _resumed;

  DateTime? lastLoadedFor(int? podcastId) {
    if (podcastId != null) {
      return services.library.podcast(podcastId)?.lastSuccessAt;
    }
    DateTime? latest;
    for (final podcast in services.library.podcasts) {
      final time = podcast.lastSuccessAt;
      if (time != null && (latest == null || time.isAfter(latest))) {
        latest = time;
      }
    }
    return latest;
  }

  bool runningFor(int? podcastId) =>
      _running.contains(null) || _running.contains(podcastId);

  bool failedFor(int? podcastId) => _failed.contains(podcastId);

  Future<void> request({int? podcastId}) async {
    if (!_active || runningFor(podcastId)) return;
    _running.add(podcastId);
    if (podcastId == null) {
      _failed.clear();
    } else {
      _failed.remove(podcastId);
    }
    notifyListeners();

    try {
      if (podcastId == null) {
        await _refreshAll();
      } else {
        await services.api.refreshPodcast(podcastId);
      }
      while (_resumed != null) {
        await _resumed!.future;
      }
      if (!_active) return;
      await services.sync.syncNow();
      if (!_active) return;
      final phase = services.sync.status.value.phase;
      if (phase == SyncPhase.error || phase == SyncPhase.offline) {
        _failed.add(podcastId);
      }
    } on Exception {
      if (_active) _failed.add(podcastId);
    } finally {
      _running.remove(podcastId);
      if (podcastId == null) {
        done = 0;
        total = 0;
      }
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _refreshAll() async {
    var status = await services.api.refresh();
    while (status != null && status.running && _active) {
      if ((status.done, status.total) != (done, total)) {
        done = status.done;
        total = status.total;
        notifyListeners();
      }
      await _wait(const Duration(seconds: 2));
      while (_resumed != null) {
        await _resumed!.future;
      }
      if (!_active) return;
      status = await services.api.refreshStatus();
    }
  }

  bool get _active => !_disposed && services.sync.isLoggedIn;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _resumed?.complete();
        _resumed = null;
      case AppLifecycleState.paused ||
          AppLifecycleState.hidden ||
          AppLifecycleState.detached:
        _resumed ??= Completer<void>();
      case AppLifecycleState.inactive:
        break;
    }
  }

  Future<void> _wait(Duration delay) {
    final waiting = _waiting = Completer<void>();
    _poll = Timer(delay, () {
      _waiting = null;
      waiting.complete();
    });
    return waiting.future;
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _resumed?.complete();
    _resumed = null;
    _poll?.cancel();
    _waiting?.complete();
    super.dispose();
  }
}

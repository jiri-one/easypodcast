import 'dart:async';

import 'package:flutter/widgets.dart';

import '../core/api.dart';
import '../core/services.dart';
import '../core/sync.dart';

class FeedRefresh extends ChangeNotifier with WidgetsBindingObserver {
  FeedRefresh(this.services) {
    final binding = WidgetsBinding.instance;
    final state = binding.lifecycleState;
    if (state != null) didChangeAppLifecycleState(state);
    binding.addObserver(this);
  }

  final AppServices services;
  bool running = false;
  bool failed = false;
  int? _podcastId;
  RefreshStatus? _status;
  Completer<void>? _resumed;

  int get total => _status?.total ?? 0;
  int get done => _status?.done ?? 0;
  bool _disposed = false;
  Timer? _poll;
  Completer<void>? _waiting;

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

  bool failedFor(int? podcastId) => failed && podcastId == _podcastId;

  Future<void> request({int? podcastId}) async {
    if (running || _disposed) return;
    running = true;
    failed = false;
    _podcastId = podcastId;
    notifyListeners();

    try {
      var status = await services.api.refresh();
      while (status != null && status.running && _active) {
        if ((status.done, status.total) != (done, total)) {
          _status = status;
          notifyListeners();
        }
        await _wait(const Duration(seconds: 2));
        while (_active && _resumed != null) {
          await _resumed!.future;
        }
        if (!_active) return;
        status = await services.api.refreshStatus();
      }
      while (_active && _resumed != null) {
        await _resumed!.future;
      }
      if (!_active) return;
      await services.sync.syncNow();
      if (!_active) return;
      final phase = services.sync.status.value.phase;
      failed = phase == SyncPhase.error || phase == SyncPhase.offline;
    } on Exception {
      failed = _active;
    } finally {
      _status = null;
      running = false;
      if (!_disposed) notifyListeners();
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

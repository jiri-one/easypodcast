import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../core/api.dart';
import '../core/models.dart';
import '../core/settings.dart';
import '../core/sync.dart';
import '../platform/android_platform.dart';
import 'http_api_client.dart';
import 'library_backup.dart';
import 'library_transfer.dart';
import 'local_api_client.dart';
import 'local_store.dart';
import 'sqflite_library.dart';

class _SyncOperation {
  Future<void>? running;
  Timer? retry;
  Duration? backoff;
  Object? error;
  int forceGeneration = 0;

  bool get waiting => retry?.isActive ?? false;

  void force() {
    forceGeneration++;
    retry?.cancel();
  }

  void clearBackoff() {
    retry?.cancel();
    retry = null;
    backoff = null;
    error = null;
  }
}

class DefaultSyncService extends SyncService with WidgetsBindingObserver {
  DefaultSyncService({
    required this._api,
    required this._library,
    required this._store,
    this._settings,
    this._networkUp,
    this._localClient,
    this.observeLifecycle = true,
    this.initialBackoff = const Duration(seconds: 5),
    this.maxBackoff = const Duration(minutes: 5),
    this.pullInterval = const Duration(minutes: 15),
    this.freshStateTimeout = const Duration(seconds: 2),
    this.queueRefreshTimeout = const Duration(seconds: 2),
    this.disconnectTimeout = const Duration(seconds: 10),
    this.logoutSendTimeout = const Duration(seconds: 2),
    this._clock = nowUtc,
  }) {
    if (_store.meta(MetaKey.localMode) == '1') _local = _newLocalClient();
    _library.activeApi = () => api;
    _status = ValueNotifier(
      SyncStatus(
        phase: isLoggedIn ? SyncPhase.idle : SyncPhase.loggedOut,
        lastSuccess: _lastSuccess,
        pending: _library.pendingCount,
      ),
    );
    _library.onPendingSend = _request;
    _library.refreshStatesAndQueue = _refreshStatesAndQueue;
    _library.onWatchPicksChanged = _refreshWatch;
  }

  final HttpApiClient _api;
  bool _moving = false;
  final LocalApiClient Function()? _localClient;
  LocalApiClient? _local;
  bool _refreshing = false;
  bool _exiting = false;
  final SqfliteLibrary _library;
  final LocalStore _store;
  final Settings? _settings;
  final Stream<bool>? _networkUp;
  final DateTime Function() _clock;

  /// Tests drive the lifecycle by calling [didChangeAppLifecycleState] themselves.
  final bool observeLifecycle;
  final Duration initialBackoff;
  final Duration maxBackoff;
  final Duration pullInterval;
  final Duration freshStateTimeout;
  final Duration queueRefreshTimeout;
  final Duration logoutSendTimeout;
  final Duration disconnectTimeout;
  bool _disconnecting = false;

  late final ValueNotifier<SyncStatus> _status;
  DateTime? get _lastSuccess {
    final last = _store.meta(MetaKey.lastSync);
    return last == null ? null : DateTime.tryParse(last)?.toUtc();
  }

  Duration? _clockSkewWarning;

  bool _started = false;
  bool _observing = false;
  bool _foreground = false;
  bool _pullWanted = false;
  bool _loggingOut = false;
  Future<void>? _identityReset;
  int _session = 0;
  final _send = _SyncOperation();
  final _catalogue = _SyncOperation();
  final _live = _SyncOperation();
  Completer<void>? _liveRequest;
  String? _liveEtag;
  bool _waitUnsupported = false;
  _SyncOperation? _lastFailure;
  Timer? _pullTimer;
  StreamSubscription<bool>? _networkSub;

  @override
  ValueListenable<SyncStatus> get status => _status;

  @override
  ApiClient get api => _local ?? _api;

  @override
  bool get isLocal => _local != null;

  @override
  bool get isLoggedIn => isLocal || _store.meta(MetaKey.token) != null;

  LocalApiClient _newLocalClient() =>
      _localClient?.call() ??
      LocalApiClient(_store, settings: _settings, clock: _clock);

  String _libraryId() {
    final random = Random.secure();
    return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replaceAllMapped(
      RegExp('[xy]'),
      (match) => (match[0] == 'x' ? random.nextInt(16) : 8 + random.nextInt(4))
          .toRadixString(16),
    );
  }

  Future<void> _revoke() async {
    try {
      await _api.logout(timeout: logoutSendTimeout).timeout(logoutSendTimeout);
    } on Object {
      // The server may already be gone.
    }
  }

  Future<void> _lastPull(int session) async {
    await sendPending(timeout: disconnectTimeout);
    if (_inSession(session)) await _attempt(_catalogue, _pull);
  }

  @override
  Future<void> useWithoutServer() async {
    if (isLocal || _disconnecting) return;
    _disconnecting = true;
    try {
      if (_identityReset case final reset?) await reset;
      final connected = isLoggedIn;
      if (connected) {
        _cancelTimers();
        await _lastPull(_session).timeout(disconnectTimeout, onTimeout: () {});
      }
      _endSessionWork();
      await (_identityReset = _library.disconnect(_libraryId(), () {
        _local = _newLocalClient();
      }));
      if (connected) unawaited(_revoke());
    } finally {
      _identityReset = null;
      _disconnecting = false;
      _startSessionWork();
    }
  }

  @override
  String get serverUrl => _store.meta(MetaKey.serverUrl) ?? '';

  @override
  String get deviceName => _store.meta(MetaKey.deviceName) ?? '';

  @override
  bool hasWatch = false;

  void _refreshWatch() {
    if (defaultTargetPlatform == TargetPlatform.android) {
      watchChannel.invokeMethod<void>('refreshWatch').ignore();
    }
  }

  @override
  Future<void> lookForWatch() async {
    try {
      hasWatch =
          await watchChannel.invokeMapMethod<String, String>('pairedWatch') !=
          null;
    } on Object {
      hasWatch = false;
    }
  }

  @override
  Future<void> signInWatch() async {
    final watch = await watchChannel
        .invokeMapMethod<String, String>('reachableWatch')
        .timeout(const Duration(seconds: 3));
    if (watch == null) throw const WatchNotNearby();
    final login = await _api.addDevice(watch['name']!);
    try {
      final session = jsonEncode({
        'server_url': _api.serverUrl,
        'token': login.token,
        'server_id': login.serverId,
      });
      final confirmed = await watchChannel
          .invokeMethod<bool>('sendSession', {
            'id': watch['id'],
            'session': utf8.encode(session),
          })
          .timeout(const Duration(seconds: 15));
      if (confirmed != true) throw StateError('Watch did not confirm sign-in');
    } on Object {
      await _api
          .revoke(login.token, timeout: logoutSendTimeout)
          .onError((_, _) {});
      rethrow;
    }
  }

  @visibleForTesting
  Duration? get currentBackoff => _send.backoff ?? _catalogue.backoff;

  @visibleForTesting
  bool get retryScheduled => _send.waiting || _catalogue.waiting;

  @override
  Future<void> login({
    required String serverUrl,
    required String username,
    required String password,
    required String deviceName,
    LibraryTransfer? transfer,
  }) async {
    if (isLocal) {
      return _connect(
        serverUrl,
        username,
        password,
        deviceName,
        transfer ?? LibraryTransfer(),
      );
    }
    final result = await _api.login(
      serverUrl: serverUrl,
      username: username,
      password: password,
      deviceName: deviceName,
    );
    if (_identityReset case final reset?) await reset;
    _endSessionWork();
    final normalized = HttpApiClient.normalizeServerUrl(serverUrl);
    await _rememberServer(_session, result.serverId!, loginUrl: normalized);
    await _store.setMeta(MetaKey.serverUrl, normalized);
    await _store.setMeta(MetaKey.deviceName, deviceName);
    await _store.setMeta(MetaKey.token, result.token);
    _startSessionWork();
  }

  Future<void> _connect(
    String address,
    String username,
    String password,
    String deviceName,
    LibraryTransfer transfer,
  ) async {
    if (_moving) throw const TransferFailed();
    _moving = true;
    LoginResult? login;
    try {
      transfer.check();
      final result = login = await _api.login(
        serverUrl: address,
        username: username,
        password: password,
        deviceName: deviceName,
      );
      transfer.check();
      _api.transferAbort = transfer.abort;
      await _moveLibrary(transfer, result, deviceName).onError((
        Object error,
        StackTrace stack,
      ) {
        if (transfer.abort.isCompleted) throw const TransferCancelled();
        if (error is TransferFailed) Error.throwWithStackTrace(error, stack);
        throw const TransferFailed();
      });
    } finally {
      _api.transferAbort = null;
      if (isLocal && login != null) {
        _api.token = login.token;
        await _revoke();
      }
      _moving = false;
      _startSessionWork();
    }
  }

  Future<void> _moveLibrary(
    LibraryTransfer transfer,
    LoginResult result,
    String deviceName,
  ) async {
    final move = ServerTransfer(_store, _api, transfer);
    await move.sendChanges();
    for (var attempt = 0; attempt < 3; attempt++) {
      await move.sendChanges();
      await move.fetchCopy();
      transfer.finishing = true;
      transfer.onProgress?.call(0, 0);
      await stopPlayer?.call();
      try {
        await _replaceLocal(
          ids: move.ids,
          install: () => move.install(_library, result, deviceName),
          activate: () => _local = null,
        );
        return;
      } on CatalogueChanged {
        continue;
      }
    }
    throw const TransferFailed();
  }

  @override
  Future<Uint8List> saveBackup() async {
    if (!isLocal || _moving) throw StateError('No local library');
    final bytes = await writeBackup(
      _store,
      _clock(),
      _library.states.toList(),
      _library.queueState,
    );
    // A backup that cannot be restored must not look saved.
    await checkBackup(bytes);
    return bytes;
  }

  @override
  Future<bool> restoreBackup(Uint8List bytes, ConfirmRestore confirm) async {
    if (!isLocal || _moving) throw StateError('No local library');
    _moving = true;
    try {
      final info = await checkBackup(bytes);
      if (!await confirm(info.created, info.count)) return false;
      await stopPlayer?.call();
      await _replaceLocal(
        ids: const {},
        install: () => restoreLibrary(_store, _libraryId(), bytes),
        activate: () => _local = _newLocalClient(),
      );
      return true;
    } finally {
      _moving = false;
      _startSessionWork();
    }
  }

  Future<void> _replaceLocal({
    required Map<int, int> ids,
    required Future<LocalSnapshot> Function() install,
    required void Function() activate,
  }) async {
    final old = _local!;
    _endSessionWork();
    try {
      await (_identityReset = _library.replace(
        ids: ids,
        downloads: downloads,
        install: install,
        activate: () {
          activate();
          // Playback started during the replacement still uses an old ID.
          return stopPlayer?.call().onError((_, _) {});
        },
      ));
      await old.close();
    } finally {
      _identityReset = null;
    }
  }

  void _startSessionWork() {
    _updateStatus();
    if (_started && isLoggedIn) {
      _updatePullTimer(restart: true);
      _request(pull: true, force: true);
      unawaited(_refreshDue());
      _updateLive();
    }
  }

  @override
  Future<void> logout() async {
    if (_loggingOut) return;
    _loggingOut = true;
    _cancelTimers();
    try {
      await sendPending(timeout: logoutSendTimeout);
    } on Object {
      // Pending changes survive an unavailable server.
    }
    _endSessionWork();
    try {
      await _api.logout();
    } on Object {
      // The local session ends even if the server cannot be told.
    } finally {
      await _forgetSession();
      _loggingOut = false;
      _updateStatus();
    }
  }

  /// The server rejected the token: the user has to log in again, local changes stay.
  void handleUnauthorized() {
    if (!isLoggedIn || isLocal || _disconnecting) return;
    _endSessionWork();
    unawaited(_forgetSession());
    _updateStatus();
  }

  Future<void> _forgetSession() => Future.wait([
    _store.setMeta(MetaKey.token, null),
    _library.forgetWatch(),
  ]);

  @override
  Future<void> start() async {
    if (_started) return;
    _started = true;
    _waitUnsupported = false;
    _settings?.addListener(_updateLive);
    if (observeLifecycle && !_observing) {
      _foreground =
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
      WidgetsBinding.instance.addObserver(this);
      _observing = true;
    }
    _networkSub ??= _networkUp?.listen((_) {
      if (!isLoggedIn) return;
      // Android reports every capability change. Keep a running wait.
      _catalogue.force();
      _request(force: true);
      _live.force();
      _updateLive();
      unawaited(_refreshDue());
    });
    _startSessionWork();
  }

  @override
  Future<void> stop() async {
    if (!_started) return;
    _settings?.removeListener(_updateLive);
    if (_networkSub case final sub?) {
      _networkSub = null;
      await sub.cancel();
    }
    _cancelTimers();
    if (isLoggedIn && _library.hasPending) _request(force: true);
    await whenIdle();
    _cancelTimers();
    _started = false;
    if (_observing) {
      WidgetsBinding.instance.removeObserver(this);
      _observing = false;
    }
  }

  @override
  Future<void> syncNow() async {
    if (!isLoggedIn) return;
    _request(pull: true, force: true);
    await whenIdle();
  }

  @override
  Future<void> freshStateBeforePlay(int episodeId) async {
    if (!isLoggedIn || _loggingOut) return;
    final session = _session;
    try {
      final remote = await api.episodeState(
        episodeId,
        timeout: freshStateTimeout,
      );
      if (remote == null ||
          remote.episodeId != episodeId ||
          !_inSession(session) ||
          _loggingOut) {
        return;
      }
      final missing = await _library.applyRemote([remote], null);
      if (missing && _inSession(session) && !_loggingOut) _pullWanted = true;
    } on ApiException catch (e) {
      if (e.statusCode == 401 && _inSession(session)) handleUnauthorized();
    } on Object {
      // Playback can start from the saved position.
    } finally {
      _kick();
    }
  }

  @override
  void setPlayingEpisode(int? episodeId) {
    _library.playingEpisodeId = episodeId;
    _updatePullTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        if (_foreground) return;
        _foreground = true;
        _waitUnsupported = false;
        if (!_started || !isLoggedIn) return;
        _updatePullTimer(restart: true);
        _lookForNews(force: true);
        _updateLive();
      case AppLifecycleState.paused ||
          AppLifecycleState.hidden ||
          AppLifecycleState.detached:
        _foreground = false;
        _updatePullTimer();
        _stopLive();
        if (_started && isLoggedIn && _library.hasPending) {
          _request(force: true);
        }
      case AppLifecycleState.inactive:
        break;
    }
  }

  @visibleForTesting
  Future<void> whenIdle() async {
    while (_send.running != null ||
        _catalogue.running != null ||
        _identityReset != null) {
      await Future.wait([?_send.running, ?_catalogue.running, ?_identityReset]);
    }
  }

  void _request({bool pull = false, bool force = false}) {
    _pullWanted |= pull;
    if (force) {
      _send.force();
      if (pull) _catalogue.force();
    }
    _kick();
  }

  void _kick() {
    if (_identityReset != null || _disconnecting) return;
    if (!_started || !isLoggedIn || _loggingOut) {
      _updateStatus();
      return;
    }
    if (_send.running == null) {
      if (!_library.hasPending) _send.clearBackoff();
      if (_hasSendablePending) _sendPending();
    }
    if (_pullWanted &&
        _send.running == null &&
        _catalogue.running == null &&
        !_catalogue.waiting) {
      _pullWanted = false;
      _attempt(_catalogue, _pull);
    }
    _updateStatus();
  }

  bool get _hasSendablePending =>
      _library.hasPending &&
      (!_send.waiting ||
          (_send.error == null && _library.hasUnrejectedPending));

  Future<void> _attempt(
    _SyncOperation operation,
    Future<void> Function(int) run,
  ) {
    final session = _session;
    return operation.running ??=
        Future<void>.microtask(() async {
          if (!_inSession(session)) return;
          final generation = operation.forceGeneration;
          try {
            await run(session);
            if (!_inSession(session)) return;
            if (operation == _send && _library.hasClockRejections) {
              operation.error = null;
              if (!operation.waiting &&
                  generation == operation.forceGeneration) {
                _scheduleRetry(operation);
              }
            } else {
              operation.clearBackoff();
            }
          } on Object catch (error) {
            if (!_inSession(session) || _loggingOut) return;
            if (error is ApiException && error.statusCode == 401) {
              handleUnauthorized();
              return;
            }
            operation.error = error;
            _lastFailure = operation;
            if (operation == _catalogue) _pullWanted = true;
            if (generation == operation.forceGeneration) {
              _scheduleRetry(operation);
            }
          }
        }).whenComplete(() {
          if (session != _session) return;
          operation.running = null;
          _kick();
        });
  }

  Future<void> _sendPending({Duration? timeout, bool sendOnly = false}) =>
      _attempt(
        _send,
        (session) => _push(session, timeout: timeout, sendOnly: sendOnly),
      );

  Future<void> _push(
    int session, {
    Duration? timeout,
    required bool sendOnly,
  }) async {
    final watch = Stopwatch()..start();
    await _library.repairRejectedTimes();
    var includeRejected = sendOnly || !_send.waiting;
    while (_inSession(session)) {
      final (:states, :queue) = _library.pendingChanges(
        includeRejected: includeRejected,
      );
      if (states.isEmpty && queue == null) return;
      final remaining = timeout == null ? null : timeout - watch.elapsed;
      if (remaining != null && remaining <= Duration.zero) return;
      final serverId = _store.meta(MetaKey.serverId);
      final StatePushResult result;
      try {
        result = await api.pushState(
          serverId: serverId,
          episodes: states,
          queue: queue,
          timeout: remaining,
        );
      } on ApiException catch (error) {
        if (error.statusCode != 409 ||
            error.serverId == null ||
            error.serverId == serverId) {
          rethrow;
        }
        await _rememberServer(session, error.serverId!);
        return;
      }
      if (!await _rememberServer(session, result.serverId!) ||
          !_inSession(session)) {
        return;
      }
      final now = _clock();
      final newClockWarning =
          result.future.isNotEmpty && !_library.hasClockRejections;
      final missing = await _library.applyPushResult(
        states,
        queue,
        result,
        now,
      );
      if (!_inSession(session)) return;
      final endedPick = result.episodes.any(
        (s) =>
            s.isFinished &&
            (_library.watch?.picked.contains(s.episodeId) ?? false),
      );
      if (!sendOnly &&
          (_send.error != null || missing || newClockWarning || endedPick)) {
        _pullWanted = true;
      }
      includeRejected = false;
    }
  }

  @override
  Future<void> sendPending({Duration? timeout}) async {
    final watch = Stopwatch()..start();
    // A send already running may fail or stop at its own deadline before it
    // carries this change, so one own attempt follows it.
    for (var round = 0; round < 2; round++) {
      final remaining = timeout == null ? null : timeout - watch.elapsed;
      if (!isLoggedIn ||
          (!_library.hasPending && _send.running == null) ||
          (remaining != null && remaining <= Duration.zero)) {
        return;
      }
      final joined = _send.running != null;
      final sending = _sendPending(timeout: remaining, sendOnly: true);
      _updateStatus();
      if (remaining == null) {
        await sending;
      } else {
        await sending.timeout(remaining, onTimeout: () {});
      }
      if (!joined) return;
    }
  }

  Future<List<EpisodeState>?> _refreshStatesAndQueue() async {
    if (!isLoggedIn || _loggingOut) return null;
    if (isLocal) return const [];
    final states = await _refreshServerQueue();
    // Disconnect keeps the episodes and makes the local queue authoritative.
    return isLocal ? const [] : states;
  }

  Future<List<EpisodeState>?> _refreshServerQueue() async {
    final session = _session;
    final watch = Stopwatch()..start();
    try {
      await sendPending(timeout: queueRefreshTimeout);
      final remaining = queueRefreshTimeout - watch.elapsed;
      if (remaining <= Duration.zero || !_inSession(session) || _loggingOut) {
        return null;
      }
      final state = await _pullState(session, timeout: remaining);
      if (!_inSession(session) || _loggingOut) return null;
      _pullWanted |= state?.missing ?? false;
      if (watch.elapsed > queueRefreshTimeout) return null;
      return state?.episodes ?? const [];
    } on ApiException catch (e) {
      if (e.statusCode == 401 && _inSession(session)) handleUnauthorized();
      return null;
    } on OfflineException {
      return null;
    } finally {
      _kick();
    }
  }

  Future<void> _pull(int session) async {
    bool isCurrent() => _inSession(session) && !_loggingOut;
    await _pullState(session);
    if (!isCurrent()) return;
    final fetched = await api.podcasts(
      ifNoneMatch: _store.meta(MetaKey.podcastsEtag),
    );
    if (!isCurrent()) return;
    if (fetched != null) {
      await _library.replacePodcasts(fetched.value);
      if (!isCurrent()) return;
      await _store.setMeta(MetaKey.podcastsEtag, fetched.etag);
    }
    Exception? listError;
    final podcasts = _library.knownPodcasts.toList();
    await fetchAll(podcasts.takeWhile((_) => isCurrent()), (podcast) async {
      if (_send.running != null || _hasSendablePending) {
        await _sendPending();
        if (!isCurrent()) return;
      }
      try {
        await _library.refreshEpisodes(podcast, isCurrent: isCurrent);
      } on OfflineException catch (error) {
        listError = error;
      }
    });
    if (listError != null) throw listError!;
    if (isCurrent()) await _store.writeStates(const [], lastSync: _clock());
  }

  Future<({List<EpisodeState> episodes, bool missing})?> _pullState(
    int session, {
    Duration? timeout,
  }) async {
    final watch = _library.watch;
    final fetched = await api.fetchState(
      ifNoneMatch: _store.meta(MetaKey.stateEtag),
      timeout: timeout,
    );
    return _applyState(session, fetched, watch, () => _inSession(session));
  }

  Future<({List<EpisodeState> episodes, bool missing})?> _applyState(
    int session,
    Fetched<StateSnapshot>? fetched,
    WatchEpisodes? previousWatch,
    bool Function() isCurrent, {
    bool live = false,
  }) async {
    if (fetched != null &&
        !await _rememberServer(session, fetched.value.serverId!)) {
      return null;
    }
    if (!isCurrent()) return null;
    if (fetched == null) {
      if (!live) _library.flushPositionUpdates();
      return null;
    }
    final snapshot = fetched.value;
    _checkClock(snapshot.serverTime);
    final playing = _library.playingEpisodeId;
    var missing = await _library.applyRemote(
      snapshot.episodes,
      snapshot.queue,
      deferPositionNotifications: live,
    );
    if (!isCurrent()) return null;
    final watch = snapshot.watch;
    final currentWatch = await _library.applyWatch(previousWatch, watch);
    if (!isCurrent()) return null;
    if (!currentWatch) {
      _request(pull: true);
      return (episodes: snapshot.episodes, missing: missing);
    }
    missing |=
        watch?.episodeIds.any((id) => _library.episode(id) == null) ?? false;
    // A protected playing episode can still need the same snapshot later.
    if (!snapshot.episodes.any((item) => item.episodeId == playing)) {
      await _store.setMeta(MetaKey.stateEtag, fetched.etag);
    }
    return (episodes: snapshot.episodes, missing: missing);
  }

  void _updateLive() {
    if (!_started ||
        !_foreground ||
        isLocal ||
        !isLoggedIn ||
        _loggingOut ||
        _disconnecting ||
        _identityReset != null ||
        !(_settings?.liveUpdates ?? false)) {
      _stopLive();
      return;
    }
    if (_waitUnsupported || _liveRequest != null || _live.waiting) return;
    final request = _liveRequest = Completer<void>();
    unawaited(_pollLive(_session, request));
  }

  Future<void> _pollLive(int session, Completer<void> request) async {
    bool isCurrent() => identical(_liveRequest, request) && _inSession(session);
    final generation = _live.forceGeneration;
    try {
      final watch = _library.watch;
      final fetched = await api.fetchState(
        ifNoneMatch: _liveEtag ?? _store.meta(MetaKey.stateEtag),
        wait: const Duration(seconds: 50),
        abort: request,
      );
      if (!isCurrent()) return;
      final state = await _applyState(
        session,
        fetched,
        watch,
        isCurrent,
        live: true,
      );
      if (!isCurrent()) return;
      if (fetched != null) _liveEtag = fetched.etag;
      _live.clearBackoff();
      if (state?.missing ?? false) _request(pull: true);
    } on StateWaitUnsupported {
      if (isCurrent()) _waitUnsupported = true;
    } on Object catch (error) {
      if (!isCurrent()) return;
      if (error is ApiException && error.statusCode == 401) {
        handleUnauthorized();
      } else if (generation == _live.forceGeneration) {
        _scheduleRetry(_live, _updateLive);
      }
    } finally {
      if (!request.isCompleted) request.complete();
      if (identical(_liveRequest, request)) {
        _liveRequest = null;
        _updateLive();
      }
    }
  }

  void _stopLive() {
    final request = _liveRequest;
    _liveRequest = null;
    request?.complete();
    _live.clearBackoff();
    _liveEtag = null;
  }

  Future<bool> _rememberServer(
    int session,
    String serverId, {
    String? loginUrl,
  }) async {
    if (loginUrl == null && !_inSession(session)) return false;
    final previous = _store.meta(MetaKey.serverId);
    if (previous == serverId) return true;
    if (_disconnecting && previous != null) {
      throw ApiException(409, 'server changed');
    }
    final previousUrl = _store.meta(MetaKey.serverUrl);
    final urlChanged =
        loginUrl != null && previousUrl != null && loginUrl != previousUrl;
    if (previous == null && !urlChanged) {
      await _store.setMeta(MetaKey.serverId, serverId);
      return true;
    }
    try {
      await (_identityReset = _library.clear(serverId));
    } finally {
      _identityReset = null;
    }
    if (loginUrl == null && session == _session) {
      _endSessionWork();
      _updatePullTimer(restart: true);
      _request(pull: true);
      _updateLive();
    }
    return false;
  }

  void _checkClock(DateTime serverTime) {
    final skew = _clock().difference(serverTime);
    final warning = skew.abs() > const Duration(minutes: 5) ? skew : null;
    // Settings shows whole minutes; finer jitter must not redraw the screen.
    if (warning?.inMinutes == _clockSkewWarning?.inMinutes) return;
    if (warning != null &&
        warning.isNegative != _clockSkewWarning?.isNegative) {
      debugPrint('EasyPodcast device time differs from server time by $skew.');
    }
    _clockSkewWarning = warning;
    _updateStatus();
  }

  void _scheduleRetry(_SyncOperation operation, [VoidCallback? retry]) {
    final next = operation.backoff == null
        ? initialBackoff
        : operation.backoff! * 2;
    operation.backoff = next > maxBackoff ? maxBackoff : next;
    operation.retry?.cancel();
    operation.retry = Timer(operation.backoff!, retry ?? _kick);
  }

  bool get _timerWanted =>
      _started &&
      isLoggedIn &&
      (_foreground || isLocal && _library.playingEpisodeId != null);

  void _updatePullTimer({bool restart = false}) {
    if (restart || !_timerWanted) {
      _pullTimer?.cancel();
      _pullTimer = null;
    }
    if (_timerWanted) {
      _pullTimer ??= Timer.periodic(pullInterval, (_) => _lookForNews());
    }
  }

  void _lookForNews({bool force = false}) {
    _request(pull: !isLocal, force: force);
    unawaited(_refreshDue());
  }

  Future<void> _refreshDue() async {
    final client = _local;
    if (client == null || _refreshing || _exiting || _moving) return;
    final session = _session;
    _refreshing = true;
    try {
      final changed = await client.refreshDue();
      if (changed && _started && !_exiting && _inSession(session)) {
        _request(pull: true, force: true);
      }
    } on Exception catch (error) {
      if (_inSession(session)) {
        debugPrint('Automatic feed refresh failed (${error.runtimeType}).');
      }
    } finally {
      if (session == _session) _refreshing = false;
    }
  }

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    _exiting = true;
    await _local?.close().timeout(const Duration(seconds: 1), onTimeout: () {});
    return AppExitResponse.exit;
  }

  void _cancelTimers() {
    _send.retry?.cancel();
    _catalogue.retry?.cancel();
    _pullTimer?.cancel();
    _pullTimer = null;
    _stopLive();
  }

  bool _inSession(int session) =>
      session == _session && isLoggedIn && _identityReset == null;

  void _endSessionWork() {
    _session++;
    _refreshing = false;
    _cancelTimers();
    _waitUnsupported = false;
    _pullWanted = false;
    for (final operation in [_send, _catalogue]) {
      operation.running = null;
      operation.clearBackoff();
    }
    _clockSkewWarning = null;
  }

  void _updateStatus() {
    final problem =
        _lastFailure?.error ??
        _send.error ??
        _catalogue.error ??
        (_library.hasClockRejections
            ? 'updated_at is more than 24 hours ahead of server time'
            : null);
    final phase = !isLoggedIn
        ? SyncPhase.loggedOut
        : problem is OfflineException
        ? SyncPhase.offline
        : problem != null
        ? SyncPhase.error
        : SyncPhase.idle;
    final error = phase == SyncPhase.error
        ? (problem is ApiException ? problem.message : '$problem')
        : null;
    final syncing = _send.running != null || _catalogue.running != null;
    final old = _status.value;
    final pending = _library.pendingCount;
    final lastSuccess = _lastSuccess;
    if (old.phase == phase &&
        old.syncing == syncing &&
        old.error == error &&
        old.clockSkewWarning == _clockSkewWarning &&
        old.pending == pending &&
        old.lastSuccess == lastSuccess) {
      return;
    }
    _status.value = SyncStatus(
      phase: phase,
      syncing: syncing,
      lastSuccess: lastSuccess,
      pending: pending,
      error: error,
      clockSkewWarning: _clockSkewWarning,
    );
  }

  void dispose() {
    _settings?.removeListener(_updateLive);
    unawaited(_networkSub?.cancel());
    _networkSub = null;
    _endSessionWork();
    _library.onPendingSend = null;
    _library.refreshStatesAndQueue = null;
    _library.onWatchPicksChanged = null;
    if (_observing) {
      WidgetsBinding.instance.removeObserver(this);
      _observing = false;
    }
    _status.dispose();
  }
}

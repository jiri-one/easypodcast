import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/models.dart';
import '../core/services.dart';
import '../core/sync.dart';
import 'cover_image.dart';
import 'eink_widgets.dart';
import 'library_views.dart' show CoverThumbnail, rowError;
import 'podcast_preview.dart';
import 'theme.dart';

class StartPage extends StatefulWidget {
  const StartPage({super.key, required this.services});

  final AppServices services;

  @override
  State<StartPage> createState() => _StartPageState();
}

class _StartPageState extends State<StartPage> {
  late bool _connect =
      widget.services.sync.serverUrl.isNotEmpty ||
      (widget.services.settings.lastServerAddress?.trim().isNotEmpty ?? false);
  bool _busy = false;
  bool _failed = false;

  Future<void> _start() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      await widget.services.sync.useWithoutServer();
    } on Object {
      _failed = true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_connect) {
      return LoginPage(
        services: widget.services,
        onBack: () => setState(() => _connect = false),
      );
    }
    final strings = context.strings;
    return _AccountPage(
      title: strings.appTitle,
      children: [
        Text(strings.startQuestion, style: buttonLabelStyle),
        const SizedBox(height: 20),
        EinkButton(
          _busy ? strings.syncLoading : strings.withoutServer,
          primary: true,
          minHeight: 52,
          onPressed: _busy ? null : _start,
          alternatives: [strings.withoutServer, strings.syncLoading],
        ),
        const SizedBox(height: 8),
        Text(strings.withoutServerHelp, style: detailStyle),
        if (_failed) EinkError(strings.disconnectFailed),
        const SizedBox(height: 24),
        EinkButton(
          strings.connectServer,
          minHeight: 52,
          onPressed: _busy ? null : () => setState(() => _connect = true),
        ),
        const SizedBox(height: 8),
        Text(strings.connectServerHelp, style: detailStyle),
      ],
    );
  }
}

class _AccountPage extends StatelessWidget {
  const _AccountPage({
    required this.title,
    required this.children,
    this.onBack,
  });

  final String title;
  final List<Widget> children;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Column(
        children: [
          EinkHeader(title, titleBar: true, onBack: onBack),
          Expanded(
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: PageList(inset: true, children: children),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class LoginPage extends StatefulWidget {
  const LoginPage({super.key, required this.services, required this.onBack});

  final VoidCallback onBack;

  final AppServices services;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  late final _server = TextEditingController(
    text:
        widget.services.settings.lastServerAddress ??
        widget.services.sync.serverUrl,
  );
  final _name = TextEditingController();
  final _password = TextEditingController();
  final _device = TextEditingController();
  late final _connecting = widget.services.sync.isLocal;
  bool _showPassword = false;
  bool _move = true;
  LibraryTransfer? _transfer;
  String? _progress;
  bool _prefilled = false;
  bool _busy = false;
  String? _error;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_prefilled) return;
    _prefilled = true;
    final saved = widget.services.sync.deviceName;
    final strings = context.strings;
    _device.text = saved.isNotEmpty
        ? saved
        : switch (Theme.of(context).platform) {
            TargetPlatform.linux => strings.defaultLinuxDevice,
            TargetPlatform.android => strings.defaultAndroidDevice,
            _ => strings.defaultDevice,
          };
  }

  Future<void> _login() async {
    if (_busy) return;
    final strings = context.strings;
    final address = _server.text.trim();
    final name = _name.text.trim();
    final password = _password.text;
    final device = _device.text.trim();
    if (!isHttpUrl(address) ||
        Uri.parse(address).hasQuery ||
        Uri.parse(address).hasFragment) {
      setState(() => _error = strings.invalidServerUrl);
      return;
    }
    if (name.isEmpty || password.isEmpty || device.isEmpty) {
      setState(() => _error = strings.loginMissing);
      return;
    }
    FocusScope.of(context).unfocus();
    if (_connecting && !_move) {
      final confirmed = await confirmAction(
        context,
        title: strings.replaceLibraryTitle,
        message: strings.replaceLibraryMessage,
        action: strings.replaceLibrary,
      );
      if (!mounted || !confirmed) return;
    }
    if (_connecting) {
      final redraw = Stopwatch();
      _transfer = LibraryTransfer(
        move: _move,
        onProgress: (done, total) {
          if (!mounted) return;
          final finishing = _transfer!.finishing;
          if (!finishing &&
              redraw.isRunning &&
              redraw.elapsed < const Duration(seconds: 2)) {
            return;
          }
          redraw
            ..reset()
            ..start();
          setState(
            () => _progress = !finishing
                ? strings.transferProgress(done, total)
                : _move
                ? strings.transferFinishing
                : strings.syncLoading,
          );
        },
      );
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.services.sync.login(
        serverUrl: address,
        username: name,
        password: password,
        deviceName: device,
        transfer: _transfer,
      );
      if (_connecting && mounted) {
        widget.services.settings.lastServerAddress = address;
        widget.onBack();
      }
    } on TransferCancelled {
      return;
    } on TransferFailed catch (error) {
      _error = error.unsupported
          ? strings.transferUnsupported
          : error.title != null
          ? strings.transferRejected(error.title!)
          : strings.transferFailed;
    } on OfflineException {
      _error = strings.loginOffline;
    } on ApiException catch (error) {
      _error = switch (error.statusCode) {
        401 => strings.loginRejected,
        429 => strings.loginRateLimit,
        _ => strings.loginFailed,
      };
    } on Exception {
      _error = strings.loginFailed;
    } finally {
      _transfer = null;
      _progress = null;
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _transfer?.cancel();
    _server.dispose();
    _name.dispose();
    _password.dispose();
    _device.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    void togglePassword() => setState(() => _showPassword = !_showPassword);

    void back() {
      if (_transfer?.finishing ?? false) return;
      _transfer?.cancel();
      if (!_busy || _connecting) widget.onBack();
    }

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) back();
      },
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): back},
        child: Focus(
          key: ValueKey(_connecting && _busy),
          autofocus: true,
          child: _AccountPage(
            title: strings.signInTitle,
            onBack: back,
            children: _connecting && _busy
                ? [
                    Text(
                      _progress ?? strings.signingIn,
                      style: buttonLabelStyle,
                    ),
                    const SizedBox(height: 16),
                    if (!(_transfer?.finishing ?? false))
                      EinkButton(strings.cancel, onPressed: back),
                  ]
                : [
                    Text(strings.loginHelp, style: detailStyle),
                    const SizedBox(height: 16),
                    AutofillGroup(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          LabeledField(
                            key: const ValueKey('login-address'),
                            label: strings.serverAddress,
                            controller: _server,
                            keyboardType: TextInputType.url,
                            hint: 'https://…',
                            onChanged: _connecting
                                ? null
                                : (text) =>
                                      widget
                                              .services
                                              .settings
                                              .lastServerAddress =
                                          text,
                            textInputAction: TextInputAction.next,
                            enabled: !_busy,
                          ),
                          LabeledField(
                            key: const ValueKey('login-name'),
                            label: strings.username,
                            controller: _name,
                            textInputAction: TextInputAction.next,
                            enabled: !_busy,
                          ),
                          LabeledField(
                            key: const ValueKey('login-password'),
                            label: strings.password,
                            controller: _password,
                            obscure: !_showPassword,
                            suffixIcon: IconButton(
                              iconSize: 24,
                              icon: Icon(
                                _showPassword
                                    ? Icons.visibility_off_outlined
                                    : Icons.visibility_outlined,
                              ),
                              tooltip: _showPassword
                                  ? strings.hidePassword
                                  : strings.showPassword,
                              onPressed: _busy ? null : togglePassword,
                            ),
                            onSubmitted: (_) => _login(),
                            enabled: !_busy,
                          ),
                          LabeledField(
                            key: const ValueKey('login-device'),
                            label: strings.deviceName,
                            controller: _device,
                            enabled: !_busy,
                            onSubmitted: (_) => _login(),
                          ),
                        ],
                      ),
                    ),
                    Text(strings.deviceNameHelp, style: detailStyle),
                    const SizedBox(height: 12),
                    if (_connecting) ...[
                      DecoratedBox(
                        position: DecorationPosition.foreground,
                        decoration: fieldFrame,
                        child: EinkToggleRow(
                          title: strings.transferLibrary,
                          description: _move
                              ? strings.transferLibraryOn
                              : strings.transferLibraryOff,
                          value: _move,
                          onPressed: () => setState(() => _move = !_move),
                          last: true,
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (_error case final String error) ...[
                      EinkError(error),
                      const SizedBox(height: 8),
                    ],
                    EinkButton(
                      _busy ? strings.signingIn : strings.signIn,
                      primary: true,
                      minHeight: 52,
                      onPressed: _login,
                      alternatives: [strings.signingIn, strings.signIn],
                    ),
                  ],
          ),
        ),
      ),
    );
  }
}

class AddPodcastPage extends StatefulWidget {
  const AddPodcastPage({
    super.key,
    required this.services,
    required this.onAdded,
    required this.preview,
    required this.onPreview,
    this.query = '',
  });

  final AppServices services;
  final ValueChanged<Podcast> onAdded;
  final DirectoryPodcast? preview;
  final ValueChanged<DirectoryPodcast> onPreview;
  final String query;

  @override
  State<AddPodcastPage> createState() => _AddPodcastPageState();
}

class _AddPodcastPageState extends State<AddPodcastPage> with ActionTapGuard {
  late final _query = TextEditingController(text: widget.query);
  final _address = TextEditingController();
  List<DirectoryPodcast>? _results;
  bool _searching = false;
  bool _adding = false;
  String? _addingResult;
  String? _searchError;
  String? _addressError;
  final _resultErrors = <String, String>{};

  bool _queried = false;

  bool get _busy => _searching || _adding;

  // Searching before the first build draws the page once, already busy.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_queried) return;
    _queried = true;
    if (widget.query.isNotEmpty) unawaited(_search());
  }

  Future<void> _search() async {
    if (_busy) return;
    final strings = context.strings;
    final query = _query.text.trim();
    if (query.runes.length < 2) {
      setState(() => _searchError = strings.directoryTooShort);
      return;
    }
    _releaseField();
    setState(() {
      _searching = true;
      _results = null;
      _searchError = null;
      _resultErrors.clear();
    });
    try {
      final results = await widget.services.api.searchDirectory(query);
      if (mounted) _results = results;
    } on Object catch (error) {
      if (mounted) {
        _searchError = switch (error) {
          OfflineException() =>
            widget.services.sync.isLocal
                ? strings.directoryNoNetwork
                : strings.directoryOffline,
          ApiException(statusCode: 404) => strings.directoryOff,
          _ => strings.directoryFailed,
        };
      }
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  Future<void> _addByAddress() async {
    if (_busy) return;
    final url = _address.text.trim();
    if (!isHttpUrl(url)) {
      setState(() => _addressError = context.strings.invalidFeedUrl);
      return;
    }
    await _subscribe(url);
  }

  Future<void> _openResult(DirectoryPodcast result) => guardAction(() async {
    if (_busy) return;
    // A hidden row passes its focus back, even to the window's close button.
    _releaseField();
    widget.onPreview(result);
  });

  Future<void> _addResult(DirectoryPodcast result) => guardAction(() async {
    if (!_busy) await _subscribe(result.feedUrl, fromDirectory: true);
  });

  Future<void> _subscribe(String url, {bool fromDirectory = false}) async {
    final strings = context.strings;
    _releaseField();
    setState(() {
      _adding = true;
      if (fromDirectory) {
        _addingResult = url;
        _resultErrors.remove(url);
      } else {
        _addressError = null;
      }
    });
    try {
      final podcast = await widget.services.library.subscribe(url);
      if (mounted) widget.onAdded(podcast);
    } on Object catch (error) {
      if (!mounted) return;
      final unavailable = error is ApiException && error.statusCode == 422;
      final failed = widget.services.sync.isLocal && error is OfflineException
          ? strings.feedUnreachable
          : strings.subscribeFailed;
      if (fromDirectory) {
        _resultErrors[url] = unavailable ? strings.feedUnavailable : failed;
      } else {
        _addressError = unavailable ? strings.invalidFeed : failed;
      }
    } finally {
      if (mounted) {
        setState(() {
          _adding = false;
          _addingResult = null;
        });
      }
    }
  }

  // Closes the keyboard but keeps focus inside the page, where the Linux keys are handled.
  void _releaseField() => FocusScope.of(context).focusedChild?.unfocus();

  @override
  void dispose() {
    _query.dispose();
    _address.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      Visibility(
        visible: widget.preview == null,
        maintainState: true,
        child: _resultsPage(context),
      ),
      if (widget.preview case final result?)
        PodcastPreviewPage(
          key: ValueKey(result.feedUrl),
          api: widget.services.api,
          result: result,
          adding: _addingResult == result.feedUrl,
          addError: _resultErrors[result.feedUrl],
          onAdd: () => _addResult(result),
        ),
    ],
  );

  Widget _resultsPage(BuildContext context) {
    final strings = context.strings;
    final statusStyle = detailStyle.copyWith(fontWeight: FontWeight.w700);
    return PageList(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LabeledField(
                label: strings.directorySearch,
                controller: _query,
                textInputAction: TextInputAction.search,
                enabled: !_busy,
                onSubmitted: (_) => _search(),
              ),
              EinkButton(
                _searching ? strings.searching : strings.search,
                primary: true,
                minHeight: 52,
                onPressed: _search,
                alternatives: [strings.search, strings.searching],
              ),
              if (_searchError case final String error) ...[
                const SizedBox(height: 8),
                EinkError(error),
              ] else if (_results?.isEmpty == true) ...[
                const SizedBox(height: 8),
                Text(strings.directoryEmpty, style: detailStyle),
              ],
            ],
          ),
        ),
        for (final result in _results ?? const <DirectoryPodcast>[])
          EinkRow(
            title: result.title,
            leading: CoverThumbnail([
              ?CoverImage.of(result.imageUrl, persist: false),
            ]),
            topAligned: true,
            details: [
              if (result.author.isNotEmpty)
                Text(result.author, style: detailStyle),
              if (result.subscribed)
                Text(strings.subscribedMark, style: statusStyle),
              if (result.feedUrl == _addingResult)
                Text(strings.addingPodcast, style: statusStyle),
              if (_resultErrors[result.feedUrl] case final String error)
                rowError(error),
            ],
            onPressed: () =>
                result.subscribed ? _addResult(result) : _openResult(result),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 24, 12, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(strings.addPodcastHelp, style: buttonLabelStyle),
              const SizedBox(height: 16),
              LabeledField(
                label: strings.feedAddress,
                controller: _address,
                keyboardType: TextInputType.url,
                enabled: !_busy,
                onSubmitted: (_) => _addByAddress(),
              ),
              if (_addressError case final String error) ...[
                EinkError(error),
                const SizedBox(height: 8),
              ],
              EinkButton(
                _adding && _addingResult == null
                    ? strings.addingPodcast
                    : strings.addPodcast,
                primary: true,
                minHeight: 52,
                onPressed: _addByAddress,
                alternatives: [strings.addPodcast, strings.addingPodcast],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

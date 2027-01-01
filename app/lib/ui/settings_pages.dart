import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/models.dart';
import '../core/services.dart';
import '../core/sync.dart';
import 'account_pages.dart';
import 'cover_image.dart';
import 'eink_widgets.dart';
import 'episode_text.dart';
import 'library_views.dart';
import 'plain_links.dart';
import 'playback_actions.dart';
import 'player_views.dart';
import 'theme.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.playback,
    required this.onServer,
    required this.onFeeds,
    required this.onOpml,
    required this.onBackup,
  });

  final PlaybackActions playback;
  final VoidCallback onServer;
  final VoidCallback onFeeds;
  final VoidCallback onOpml;
  final VoidCallback onBackup;

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final services = playback.services;
    final settings = services.settings;
    const version = String.fromEnvironment(
      'EASYPODCAST_VERSION',
      defaultValue: '1.0.0',
    );
    return PageList(
      key: const PageStorageKey('settings-list'),
      children: [
        if (services.sync.isLocal)
          EinkRow(
            title: strings.server,
            details: [Text(strings.noServer, style: detailStyle)],
            trailing: const Icon(Icons.chevron_right),
            onPressed: onServer,
          )
        else
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              EinkRow(
                title: strings.server,
                trailing: const Icon(Icons.chevron_right),
                onPressed: onServer,
                last: true,
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 4,
                  children: [
                    ServerStatusLine(services: services),
                    if (services.sync.status.value.clockSkewWarning
                        case final skew?)
                      Text(
                        strings.serverClockSkew(skew.abs().inMinutes),
                        style: detailStyle,
                      ),
                  ],
                ),
              ),
              const Divider(height: 1),
            ],
          ),
        EinkToggleRow(
          title: strings.continueQueue,
          description: settings.autoplayQueue
              ? strings.continueQueueOn
              : strings.continueQueueOff,
          value: settings.autoplayQueue,
          onPressed: () => settings.autoplayQueue = !settings.autoplayQueue,
        ),
        EinkToggleRow(
          title: strings.showSpeedAndSleep,
          value: settings.showSpeedAndSleep,
          onPressed: () {
            // A hidden sleep timer would stop playback with nothing on screen.
            if (settings.showSpeedAndSleep) services.player.setSleepTimer(null);
            settings.showSpeedAndSleep = !settings.showSpeedAndSleep;
          },
        ),
        if (settings.showSpeedAndSleep)
          EinkRow(
            title: strings.speed,
            details: [
              Text(
                speedText(strings, services.player.speed),
                style: detailStyle,
              ),
            ],
            trailing: const Icon(Icons.chevron_right),
            onPressed: () => showSpeedChoices(context, playback),
          ),
        _SecondsRow(
          title: strings.skipBack,
          options: const [10, 15, 30],
          value: settings.skipBackSeconds,
          onChange: (value) => settings.skipBackSeconds = value,
        ),
        _SecondsRow(
          title: strings.skipForward,
          options: const [15, 30, 60],
          value: settings.skipForwardSeconds,
          onChange: (value) => settings.skipForwardSeconds = value,
        ),
        if (!services.sync.isLocal)
          EinkToggleRow(
            title: strings.liveUpdates,
            description: settings.liveUpdates
                ? strings.liveUpdatesOn
                : strings.liveUpdatesOff,
            value: settings.liveUpdates,
            onPressed: () => settings.liveUpdates = !settings.liveUpdates,
          ),
        if (downloadsAvailable) ...[
          EinkToggleRow(
            title: strings.downloadWifi,
            value: settings.downloadOnWifiOnly,
            onPressed: () =>
                settings.downloadOnWifiOnly = !settings.downloadOnWifiOnly,
          ),
          EinkToggleRow(
            title: strings.keepQueueDownloaded,
            value: settings.keepQueueDownloaded,
            onPressed: () =>
                settings.keepQueueDownloaded = !settings.keepQueueDownloaded,
          ),
          EinkToggleRow(
            title: strings.deletePlayedDownloads,
            value: settings.deleteAfterPlayed,
            onPressed: () =>
                settings.deleteAfterPlayed = !settings.deleteAfterPlayed,
          ),
        ],
        EinkToggleRow(
          title: strings.alphabeticalPodcasts,
          value: settings.alphabeticalPodcasts,
          onPressed: () =>
              settings.alphabeticalPodcasts = !settings.alphabeticalPodcasts,
        ),
        EinkRow(
          title: strings.feedStatus,
          trailing: const Icon(Icons.chevron_right),
          onPressed: onFeeds,
        ),
        EinkRow(
          title: strings.opml,
          trailing: const Icon(Icons.chevron_right),
          onPressed: onOpml,
        ),
        if (services.sync.isLocal)
          EinkRow(
            title: strings.backup,
            trailing: const Icon(Icons.chevron_right),
            onPressed: onBackup,
          ),
        EinkRow(title: strings.version(version)),
      ],
    );
  }
}

class _SecondsRow extends StatelessWidget {
  const _SecondsRow({
    required this.title,
    required this.options,
    required this.value,
    required this.onChange,
  });

  final String title;
  final List<int> options;
  final int value;
  final ValueChanged<int> onChange;

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    return EinkRow(
      title: title,
      details: [
        if (!options.contains(value))
          Text(strings.seconds(value), style: detailStyle),
        const SizedBox(height: 6),
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<int>(
            segments: [
              for (final seconds in options)
                ButtonSegment(
                  value: seconds,
                  label: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 30),
                    child: Align(
                      widthFactor: 1,
                      heightFactor: 1,
                      child: Text(
                        strings.seconds(seconds),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
                ),
            ],
            expandedInsets: EdgeInsets.zero,
            selected: {if (options.contains(value)) value},
            emptySelectionAllowed: !options.contains(value),
            showSelectedIcon: false,
            onSelectionChanged: (selected) => onChange(selected.single),
            style: ButtonStyle(
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              textStyle: WidgetStatePropertyAll(
                Theme.of(context).textTheme.labelLarge!.merge(buttonLabelStyle),
              ),
              padding: const WidgetStatePropertyAll(
                EdgeInsets.symmetric(vertical: 9),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class ServerStatusLine extends StatelessWidget {
  const ServerStatusLine({super.key, required this.services});

  final AppServices services;

  @override
  Widget build(BuildContext context) {
    final status = services.sync.status.value;
    final strings = context.strings;
    final problem = syncProblem(context, status);
    final last = status.lastSuccess;
    final lastSync = last == null
        ? (loadingLibrary(services)
              ? strings.syncLoading
              : strings.serverConnected)
        : strings.serverLastSync(
            [
              if (!DateUtils.isSameDay(last.toLocal(), DateTime.now()))
                dateText(strings, last),
              clockText(strings, last),
            ].join(' '),
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        if (status.pending > 0)
          TextButton(
            onPressed: services.sync.syncNow,
            style: const ButtonStyle(
              alignment: AlignmentDirectional.centerStart,
              padding: WidgetStatePropertyAll(EdgeInsets.zero),
            ),
            child: UnderlinedText.rich(
              TextSpan(
                text:
                    strings.pendingChanges(status.pending) + metadataSeparator,
                children: [UnderlinedSpan(text: strings.sendNow)],
              ),
              style: detailStyle,
            ),
          )
        else if (last != null || problem == null)
          Text(lastSync, style: detailStyle),
        if (problem != null)
          DefaultTextStyle.merge(style: detailStyle, child: EinkError(problem)),
      ],
    );
  }
}

// A late discovery would move the sign-out button under a finger.
Future<bool> watchForServerPage(Future<bool> lookup) =>
    lookup.timeout(const Duration(milliseconds: 60), onTimeout: () => false);

enum _WatchResult { signedIn, notNearby, failed }

class ServerPage extends StatefulWidget {
  const ServerPage({super.key, required this.services, required this.hasWatch});

  final AppServices services;
  final bool hasWatch;

  @override
  State<ServerPage> createState() => _ServerPageState();
}

class _ServerPageState extends State<ServerPage> {
  bool _disconnecting = false;
  bool _disconnectFailed = false;
  bool _loggingOut = false;
  late bool _hasWatch = widget.hasWatch;
  bool _signingInWatch = false;
  _WatchResult? _watchResult;

  bool get _busy => _disconnecting || _loggingOut || _signingInWatch;

  Future<void> _signInWatch() async {
    if (_busy) return;
    setState(() {
      _signingInWatch = true;
      _watchResult = null;
    });
    try {
      await widget.services.sync.signInWatch();
      _watchResult = _WatchResult.signedIn;
    } on WatchNotNearby {
      _watchResult = _WatchResult.notNearby;
    } on Object {
      _watchResult = _WatchResult.failed;
    } finally {
      if (mounted) setState(() => _signingInWatch = false);
    }
  }

  Future<void> _disconnect() async {
    if (_busy) return;
    final strings = context.strings;
    final confirmed = await confirmAction(
      context,
      title: strings.disconnectServer,
      message: strings.disconnectServerHelp,
      action: strings.disconnect,
    );
    if (!mounted || !confirmed || _busy) return;
    setState(() {
      _disconnecting = true;
      _disconnectFailed = false;
      _failed = false;
      _watchResult = null;
    });
    try {
      await widget.services.sync.useWithoutServer();
    } on Object {
      _disconnectFailed = true;
    } finally {
      if (mounted) setState(() => _disconnecting = false);
    }
  }

  bool _failed = false;

  Future<void> _logout() async {
    if (_busy) return;
    setState(() {
      _loggingOut = true;
      _failed = false;
      _watchResult = null;
    });
    final services = widget.services;
    try {
      try {
        await services.player.stop();
      } finally {
        await services.sync.logout();
      }
    } on Exception {
      _failed = true;
    } finally {
      if (mounted) setState(() => _loggingOut = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final sync = widget.services.sync;
    if (sync.isLocal) {
      return PageList(
        children: [
          PageMessage(strings.noServerHelp),
          Padding(
            padding: const EdgeInsets.all(12),
            child: EinkButton(
              strings.connectServer,
              onPressed: () => showEinkDialog<void>(
                context: context,
                barrierDismissible: false,
                builder: (context) => LoginPage(
                  services: widget.services,
                  onBack: () async {
                    if (!sync.isLocal) {
                      final found = await watchForServerPage(sync.hasWatch());
                      if (!mounted || !context.mounted) return;
                      setState(() => _hasWatch = found);
                    }
                    Navigator.pop(context);
                  },
                ),
              ),
            ),
          ),
        ],
      );
    }
    return PageList(
      children: [
        EinkRow(
          title: strings.serverAddress,
          details: [
            Text(sync.serverUrl, style: detailStyle),
            ServerStatusLine(services: widget.services),
          ],
        ),
        if (sync.deviceName.isNotEmpty)
          EinkRow(
            title: strings.deviceName,
            details: [Text(sync.deviceName, style: detailStyle)],
          ),
        if (_hasWatch) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
            child: EinkButton(
              _signingInWatch ? strings.signingInWatch : strings.signInWatch,
              onPressed: _busy ? null : _signInWatch,
              alternatives: [strings.signInWatch, strings.signingInWatch],
            ),
          ),
          if (_watchResult case final result?)
            switch (result) {
              _WatchResult.signedIn => PageMessage(strings.watchSignedIn),
              _WatchResult.notNearby => EinkError(
                strings.watchNotNearby,
                inset: true,
              ),
              _WatchResult.failed => EinkError(
                strings.watchSignInFailed,
                inset: true,
              ),
            },
        ],
        PageMessage(strings.serverChangeHelp),
        if (_failed) EinkError(strings.actionFailed, inset: true),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: EinkButton(
            _loggingOut ? strings.loggingOut : strings.logout,
            onPressed: _busy ? null : _logout,
            alternatives: [strings.loggingOut, strings.logout],
          ),
        ),
        if (_disconnectFailed) EinkError(strings.disconnectFailed, inset: true),
        Padding(
          padding: const EdgeInsets.all(12),
          child: EinkButton(
            _disconnecting ? strings.disconnecting : strings.disconnectServer,
            onPressed: _busy ? null : _disconnect,
            alternatives: [strings.disconnectServer, strings.disconnecting],
          ),
        ),
      ],
    );
  }
}

class AboutPodcastPage extends StatefulWidget {
  const AboutPodcastPage({
    super.key,
    required this.services,
    required this.podcast,
    this.menu = false,
    this.desktopPanel = false,
  });

  final AppServices services;
  final Podcast podcast;
  final bool menu;
  final bool desktopPanel;

  @override
  State<AboutPodcastPage> createState() => _AboutPodcastPageState();
}

class _AboutPodcastPageState extends State<AboutPodcastPage>
    with ActionTapGuard {
  String? _error;
  bool? _subscribing;
  // The switch shows the requested value until the server answers.
  bool? _requestedShow;
  Timer? _closeGuard;

  @override
  void dispose() {
    _closeGuard?.cancel();
    super.dispose();
  }

  Future<void> _toggleShowInNewEpisodes() => guardAction(() async {
    final podcast = widget.podcast;
    final show = !podcast.showInNewEpisodes;
    setState(() {
      _error = null;
      _requestedShow = show;
    });
    try {
      await widget.services.library.setShowInNewEpisodes(podcast.id, show);
    } on Exception catch (error) {
      if (mounted) _error = actionError(context, error);
    } finally {
      if (mounted) setState(() => _requestedShow = null);
    }
  });

  Future<void> _changeSubscription() => guardAction(() async {
    final podcast = widget.podcast;
    final strings = context.strings;
    if (_error != null) setState(() => _error = null);
    try {
      if (podcast.subscribed) {
        final confirmed = await confirmAction(
          context,
          title: strings.unsubscribeTitle,
          message: strings.unsubscribeHelp,
          action: strings.unsubscribe,
        );
        if (!mounted) return;
        _closeGuard = Timer(doubleTapGuard, () {});
        if (!confirmed) return;
        setState(() => _subscribing = false);
        await widget.services.library.unsubscribe(podcast.id);
      } else {
        setState(() => _subscribing = true);
        await widget.services.library.subscribe(podcast.feedUrl);
      }
    } on Exception catch (error) {
      if (mounted) _error = actionError(context, error);
    } finally {
      if (mounted) setState(() => _subscribing = null);
    }
  });

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final podcast = widget.podcast;
    final menu = widget.menu;
    final button = EinkButton(
      switch (_subscribing) {
        true => strings.addingPodcast,
        false => strings.unsubscribing,
        null => podcast.subscribed ? strings.unsubscribe : strings.resubscribe,
      },
      onPressed: _changeSubscription,
      alternatives: [
        strings.unsubscribe,
        strings.unsubscribing,
        strings.resubscribe,
        strings.addingPodcast,
      ],
    );
    final heading = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(podcast.title, style: headingStyle),
        if (podcast.author.isNotEmpty) Text(podcast.author, style: detailStyle),
      ],
    );
    final covers = widget.desktopPanel
        ? coverUrls(null, podcast)
        : const <String>[];
    final children = [
      if (menu)
        button
      else
        Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              CoverHeading(urls: covers, child: heading),
              if (podcast.description.isNotEmpty) ...[
                const SizedBox(height: 12),
                PlainLinks(podcast.description, style: buttonLabelStyle),
              ],
              const SizedBox(height: 12),
              Text(strings.feedAddress, style: buttonLabelStyle),
              PlainLinks(podcast.feedUrl),
              const SizedBox(height: 8),
              FeedStatusText(podcast),
              const SizedBox(height: 16),
              button,
            ],
          ),
        ),
      if (podcast.subscribed) ...[
        if (menu) const SizedBox(height: 6) else const Divider(height: 1),
        EinkToggleRow(
          title: strings.showInNewEpisodes,
          value: _requestedShow ?? podcast.showInNewEpisodes,
          onPressed: _toggleShowInNewEpisodes,
        ),
      ] else
        PageMessage(strings.notSubscribed),
      if (_error case final error?) ...[
        if (menu) const SizedBox(height: 6),
        EinkError(error, inset: !menu),
      ],
    ];
    if (!menu) return PageList(children: children);
    return EinkDialogPanel(
      title: podcast.title,
      actions: [
        TextButton(
          // A double tap on the confirmation would otherwise end on this button.
          onPressed: _subscribing == null
              ? () {
                  if (_closeGuard?.isActive != true) Navigator.pop(context);
                }
              : null,
          child: Text(strings.close, style: buttonLabelStyle),
        ),
      ],
      children: children,
    );
  }
}

Future<void> showPodcastMenu(
  BuildContext context,
  AppServices services,
  Podcast podcast,
) => showEinkDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (context) => ListenableBuilder(
    listenable: services.library,
    builder: (context, _) {
      final route = ModalRoute.of(context)!;
      final current = services.library.podcast(podcast.id);
      if (current != null && current.subscribed) {
        return Offstage(
          // A taller menu would show around the confirmation above it.
          offstage: !route.isCurrent,
          child: AboutPodcastPage(
            services: services,
            podcast: current,
            menu: true,
          ),
        );
      }
      // Wait for any confirmation above the menu to close.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isCurrent) route.navigator!.pop();
      });
      return const SizedBox.shrink();
    },
  ),
);

class FeedStatusText extends StatelessWidget {
  const FeedStatusText(
    this.podcast, {
    super.key,
    this.showLastLoaded = true,
    this.liveRegion = true,
  });

  final Podcast podcast;
  final bool showLastLoaded;
  final bool liveRegion;

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final time = podcast.lastSuccessAt;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4,
      children: [
        if (showLastLoaded)
          Text(
            time == null
                ? strings.feedNeverLoaded
                : strings.feedLastLoaded(
                    dateText(strings, time),
                    clockText(strings, time),
                  ),
            style: detailStyle,
          ),
        if (podcast.lastError case final String error when error.isNotEmpty)
          DefaultTextStyle.merge(
            style: detailStyle,
            child: EinkError(
              '${strings.feedUnavailable} ${maskUrlCredentials(error)}',
              liveRegion: liveRegion,
            ),
          ),
      ],
    );
  }
}

class FeedStatusPage extends StatelessWidget {
  const FeedStatusPage({
    super.key,
    required this.services,
    required this.onOpen,
  });

  final AppServices services;
  final ValueChanged<Podcast> onOpen;

  @override
  Widget build(BuildContext context) {
    final podcasts = services.library.podcasts;
    if (podcasts.isEmpty) return PageMessage(context.strings.podcastsEmpty);
    return ListView.builder(
      key: const PageStorageKey('feed-status-list'),
      itemCount: podcasts.length,
      itemBuilder: (context, index) {
        final podcast = podcasts[index];
        return EinkRow(
          title: podcast.title,
          details: [FeedStatusText(podcast, liveRegion: false)],
          trailing: const Icon(Icons.chevron_right),
          onPressed: () => onOpen(podcast),
        );
      },
    );
  }
}

enum _OpmlAction { import, export }

class OpmlPage extends StatefulWidget {
  const OpmlPage({super.key, required this.services});

  final AppServices services;

  @override
  State<OpmlPage> createState() => _OpmlPageState();
}

class _OpmlPageState extends State<OpmlPage> {
  final _contents = TextEditingController();
  _OpmlAction? _busy;
  String? _message;
  bool _failed = false;
  List<({String feedUrl, String error})> _failedFeeds = const [];

  Future<void> _run(_OpmlAction action) async {
    if (_busy != null) return;
    final strings = context.strings;
    final contents = _contents.text.trim();
    if (action == _OpmlAction.import && contents.isEmpty) {
      setState(() {
        _failed = true;
        _message = strings.opmlInvalid;
        _failedFeeds = const [];
      });
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = action;
      _message = null;
      _failed = false;
      _failedFeeds = const [];
    });
    final services = widget.services;
    try {
      switch (action) {
        case _OpmlAction.import:
          final result = await services.api.importOpml(contents);
          _failedFeeds = result.failed;
          _failed = _failedFeeds.isNotEmpty;
          _message = strings.opmlSummary(
            result.added,
            result.existing,
            result.failed.length,
          );
          await services.sync.syncNow();
        case _OpmlAction.export:
          final data = await services.api.exportOpml();
          if (!mounted) return;
          await Clipboard.setData(ClipboardData(text: data));
          _message = strings.opmlCopied;
      }
    } on ApiException catch (error) {
      _failed = true;
      _message = error.statusCode == 400 || error.statusCode == 422
          ? strings.opmlInvalid
          : strings.opmlFailed;
    } on Exception {
      _failed = true;
      _message = strings.opmlFailed;
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  void dispose() {
    _contents.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.all(12),
          sliver: SliverList.list(
            children: [
              Text(strings.opmlHelp, style: buttonLabelStyle),
              const SizedBox(height: 12),
              LabeledField(
                label: strings.opmlContent,
                controller: _contents,
                enabled: _busy == null,
                lines: 4,
              ),
              EinkButton(
                _busy == _OpmlAction.import
                    ? strings.opmlImporting
                    : strings.opmlImport,
                primary: true,
                onPressed: () => _run(_OpmlAction.import),
              ),
              const SizedBox(height: 8),
              EinkButton(
                _busy == _OpmlAction.export
                    ? strings.opmlExporting
                    : strings.opmlExport,
                onPressed: () => _run(_OpmlAction.export),
              ),
              if (_message case final String message)
                _failed
                    ? EinkError(message, inset: true)
                    : PageMessage(message),
            ],
          ),
        ),
        SliverList.builder(
          itemCount: _failedFeeds.length,
          itemBuilder: (context, index) {
            final failure = _failedFeeds[index];
            return EinkRow(
              title: maskUrlCredentials(failure.feedUrl),
              details: [
                Text(maskUrlCredentials(failure.error), style: detailStyle),
              ],
            );
          },
        ),
      ],
    );
  }
}

class BackupPage extends StatefulWidget {
  const BackupPage({super.key, required this.services});

  final AppServices services;

  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  bool? _restoring;
  String? _error;
  String? _message;

  Future<void> _run({required bool restore}) async {
    if (_restoring != null) return;
    final strings = context.strings;
    final sync = widget.services.sync;
    setState(() {
      _restoring = restore;
      _message = _error = null;
    });
    try {
      if (restore) {
        final file = await FilePicker.pickFile(
          dialogTitle: strings.backupRestore,
        );
        if (file == null || !mounted) return;
        // A large file picked by mistake would not fit in memory.
        if ((await file.length() ?? 0) > 256 * 1024 * 1024) {
          throw const FormatException();
        }
        final bytes = await file.readAsBytes();
        final restored = await sync.restoreBackup(bytes, (time, count) async {
          if (!mounted) return false;
          final date = fullDateText(strings, time);
          return confirmAction(
            context,
            title: strings.backupRestoreTitle,
            message: strings.backupRestoreMessage(date, count),
            action: strings.backupRestore,
          );
        });
        if (restored) _message = strings.backupRestored;
      } else {
        final date = DateTime.now().toIso8601String().substring(0, 10);
        final bytes = await sync.saveBackup();
        if (!mounted) return;
        final saved = await FilePicker.saveFile(
          dialogTitle: strings.backupSave,
          fileName: 'EasyPodcast-$date.json.gz',
          bytes: bytes,
        );
        if (saved != null) _message = strings.backupSaved;
      }
    } on BackupTooNew {
      _error = strings.backupTooNew;
    } on FormatException {
      _error = restore ? strings.backupInvalid : strings.backupSaveFailed;
    } on Object {
      _error = restore ? strings.actionFailed : strings.backupSaveFailed;
    } finally {
      // Android's picker leaves a copy of the file in the cache.
      if (restore) FilePicker.clearTemporaryFiles().ignore();
      if (mounted) setState(() => _restoring = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    return PageList(
      inset: true,
      children: [
        Text(strings.backupHelp, style: detailStyle),
        const SizedBox(height: 16),
        EinkButton(
          _restoring == false ? strings.backupSaving : strings.backupSave,
          onPressed: _restoring == null ? () => _run(restore: false) : null,
          alternatives: [strings.backupSave, strings.backupSaving],
          primary: true,
        ),
        const SizedBox(height: 12),
        EinkButton(
          _restoring == true ? strings.backupRestoring : strings.backupRestore,
          onPressed: _restoring == null ? () => _run(restore: true) : null,
          alternatives: [strings.backupRestore, strings.backupRestoring],
        ),
        const SizedBox(height: 12),
        if (_error case final text?) EinkError(text),
        if (_message case final text?) Text(text, style: buttonLabelStyle),
      ],
    );
  }
}

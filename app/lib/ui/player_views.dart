import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../core/player.dart';
import '../core/sync.dart';
import '../l10n/app_localizations.dart';
import 'cover_image.dart';
import 'eink_widgets.dart';
import 'episode_text.dart';
import 'playback_actions.dart';
import 'playback_position.dart';
import 'theme.dart';

const _miniProgressHeight = 8.0;

class MiniPlayer extends StatelessWidget {
  const MiniPlayer({
    super.key,
    required this.playback,
    required this.onOpen,
    this.showProblem = true,
  });

  final PlaybackActions playback;
  final VoidCallback onOpen;
  final bool showProblem;

  @override
  Widget build(BuildContext context) {
    final problem = showProblem ? PlaybackProblem(playback: playback) : null;
    final episode = playback.target;
    if (episode == null) return problem ?? const SizedBox.shrink();
    final strings = context.strings;
    final playing = playback.playing(episode.id);
    final playPause = FilledButton(
      onPressed: () => playback.toggle(),
      style: const ButtonStyle(
        minimumSize: WidgetStatePropertyAll(Size(84, 58)),
        padding: WidgetStatePropertyAll(EdgeInsets.all(4)),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(playing ? Icons.pause : Icons.play_arrow, size: 24),
          IndexedStack(
            alignment: Alignment.center,
            index: playing ? 1 : 0,
            children: [
              Text(strings.play, style: buttonLabelStyle),
              Text(strings.pause, style: buttonLabelStyle),
            ],
          ),
        ],
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ?problem,
        RepaintBoundary(
          child: Stack(
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 72),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    8,
                    _miniProgressHeight + 2,
                    8,
                    4,
                  ),
                  child: LayoutBuilder(
                    builder: (context, bounds) => Row(
                      spacing: 8,
                      children: [
                        Expanded(
                          child: TextButton(
                            onPressed: onOpen,
                            style: const ButtonStyle(
                              alignment: AlignmentDirectional.centerStart,
                              padding: WidgetStatePropertyAll(
                                EdgeInsets.symmetric(horizontal: 4),
                              ),
                            ),
                            child: UnderlinedText(
                              _waitingText(strings, playback, episode) ??
                                  episode.title,
                              style: buttonLabelStyle,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                        ConstrainedBox(
                          constraints: BoxConstraints(
                            maxWidth: bounds.maxWidth * 0.4,
                          ),
                          child: playPause,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                top: 0,
                child: IgnorePointer(
                  child: PlaybackPositionView(
                    playback: playback,
                    episode: episode,
                    key: ValueKey(episode.id),
                    sparse: true,
                    builder: (context, elapsed, duration) => SizedBox(
                      height: _miniProgressHeight,
                      child: DecoratedBox(
                        decoration: const BoxDecoration(
                          border: Border.symmetric(horizontal: BorderSide()),
                        ),
                        child: FractionallySizedBox(
                          key: const ValueKey('mini-progress'),
                          alignment: Alignment.centerLeft,
                          widthFactor: playedFraction(elapsed, duration),
                          child: const ColoredBox(color: Colors.black),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class PlaybackProblem extends StatelessWidget {
  const PlaybackProblem({super.key, required this.playback});

  final PlaybackActions playback;

  @override
  Widget build(BuildContext context) {
    final services = playback.services;
    final error = services.player.lastPlaybackError;
    final id = error?.episode.id ?? playback.failedEpisodeId;
    if (error == null && !playback.failed) return const SizedBox.shrink();
    final strings = context.strings;
    final offline =
        id != null &&
        services.sync.status.value.phase == SyncPhase.offline &&
        services.downloads.localFileOf(id) == null;
    final reason = switch (error?.reason) {
      PlaybackErrorReason.loadFailed =>
        offline ? strings.playbackOffline : strings.playbackLoadFailed,
      PlaybackErrorReason.streamFailed =>
        offline ? strings.playbackOffline : strings.playbackStreamFailed,
      PlaybackErrorReason.seekFailed => strings.playbackSeekFailed,
      PlaybackErrorReason.audioFocusUnavailable =>
        strings.playbackFocusUnavailable,
      null =>
        offline && playback.failedPlaying
            ? strings.playbackOffline
            : strings.playbackFailed,
    };
    return EinkError(
      error == null ? reason : '${error.episode.title}\n$reason',
      inset: true,
      action: error == null
          ? null
          : EinkButton(strings.retry, onPressed: playback.retry),
    );
  }
}

const _playControlSize = 76.0;

class PlayerPage extends StatelessWidget {
  const PlayerPage({
    super.key,
    required this.playback,
    required this.onEpisode,
    required this.sleepAvailable,
  });

  final PlaybackActions playback;
  final ValueChanged<Episode> onEpisode;
  final bool sleepAvailable;

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final episode = playback.target;
    if (episode == null) {
      return PageList(
        children: [
          PlaybackProblem(playback: playback),
          if (playback.seekUnavailable)
            Semantics(
              liveRegion: true,
              child: PageMessage(strings.seekUnavailable),
            ),
          PageMessage(strings.noPlayback),
        ],
      );
    }
    final services = playback.services;
    final settings = services.settings;
    final podcast = services.library.podcast(episode.podcastId);
    final next = services.library.queue
        .where((item) => item.id != episode.id)
        .firstOrNull;
    final covers = coverUrls(episode, podcast);
    final playing = playback.playing(episode.id);
    final playText = playLabel(context, playback, episode);
    final player = services.player;
    final sleepEnd = player.sleepDeadline;
    final sleepOn = player.sleepAtEndOfEpisode || sleepEnd != null;
    final sleepValue = player.sleepAtEndOfEpisode
        ? strings.sleepEndValue
        : sleepEnd != null
        ? strings.sleepUntil(clockText(strings, sleepEnd))
        : strings.sleepOff;

    final controls = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6,
      children: [
        TextButton(
          onPressed: () => onEpisode(episode),
          style: const ButtonStyle(
            alignment: AlignmentDirectional.centerStart,
            padding: WidgetStatePropertyAll(EdgeInsets.zero),
          ),
          child: UnderlinedText(episode.title, style: headingStyle),
        ),
        if (services.player.lastPlaybackError != null || playback.failed)
          PlaybackProblem(playback: playback),
        PlaybackTimeline(
          key: ValueKey(episode.id),
          playback: playback,
          episode: episode,
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              flex: 3,
              child: _SkipControl(
                icon: Icons.fast_rewind,
                label: strings.skipBackValue(settings.skipBackSeconds),
                onPressed: playback.skipBack,
              ),
            ),
            Expanded(
              flex: 4,
              child: Column(
                spacing: 6,
                children: [
                  SizedBox.square(
                    dimension: _playControlSize,
                    child: FilledButton(
                      onPressed: () => playback.toggle(),
                      style: const ButtonStyle(
                        shape: WidgetStatePropertyAll(CircleBorder()),
                        padding: WidgetStatePropertyAll(EdgeInsets.zero),
                      ),
                      child: Icon(
                        playing ? Icons.pause : Icons.play_arrow,
                        size: 38,
                        semanticLabel: playText,
                      ),
                    ),
                  ),
                  // The longer labels wrap on narrow phones; reserve their height.
                  ExcludeSemantics(
                    child: IndexedStack(
                      alignment: Alignment.topCenter,
                      children: [
                        for (final label in {
                          playText,
                          strings.play,
                          strings.pause,
                          strings.checkingPosition,
                          strings.loadingPlayback,
                        })
                          Text(
                            label,
                            textAlign: TextAlign.center,
                            style: buttonLabelStyle,
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              flex: 3,
              child: _SkipControl(
                icon: Icons.fast_forward,
                label: strings.skipForwardValue(settings.skipForwardSeconds),
                onPressed: playback.skipForward,
              ),
            ),
          ],
        ),
        if (settings.showSpeedAndSleep)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8,
            children: [
              Expanded(
                child: _PlayerOption(
                  title: strings.speed,
                  value: speedText(strings, player.speed),
                  onPressed: () => showSpeedChoices(context, playback),
                ),
              ),
              if (sleepAvailable)
                Expanded(
                  child: _PlayerOption(
                    title: strings.sleep,
                    value: sleepValue,
                    selected: sleepOn,
                    onPressed: () => _showSleepChoices(context, playback),
                  ),
                ),
            ],
          ),
        if (next != null)
          TextButton(
            onPressed: () => onEpisode(next),
            style: const ButtonStyle(
              alignment: AlignmentDirectional.centerStart,
              padding: WidgetStatePropertyAll(EdgeInsets.zero),
            ),
            child: UnderlinedText(
              strings.nextInQueue(next.title),
              style: buttonLabelStyle,
            ),
          ),
      ],
    );
    return Stack(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
          child: LayoutBuilder(
            builder: (context, bounds) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (covers.isNotEmpty)
                  Flexible(
                    child: Align(
                      alignment: Alignment.topCenter,
                      heightFactor: 1,
                      child: CoverArt(urls: covers, bottomGap: 8),
                    ),
                  ),
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: bounds.maxHeight),
                  child: SingleChildScrollView(child: controls),
                ),
              ],
            ),
          ),
        ),
        if (playback.seekUnavailable)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: IgnorePointer(
              child: EinkError(strings.seekUnavailable, inset: true),
            ),
          ),
      ],
    );
  }
}

class CoverHeading extends StatefulWidget {
  const CoverHeading({
    super.key,
    required this.urls,
    required this.child,
    this.above = false,
  });

  final List<String> urls;
  final Widget child;
  final bool above;

  @override
  State<CoverHeading> createState() => _CoverHeadingState();
}

class _CoverHeadingState extends State<CoverHeading> with ActionTapGuard {
  @override
  Widget build(BuildContext context) {
    final urls = widget.urls;
    if (urls.isEmpty) return widget.child;
    // A phone already shows the cover across the page. The guard ignores the
    // second click of a double click that closed the zoom.
    final ValueChanged<List<String>>? enlarge = linuxDesktop
        ? (shown) => unawaited(guardAction(() => _enlarge(context, shown)))
        : null;
    if (widget.above) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Loose, so a cover that fails to load leaves no gap above the title;
          // half the screen at most keeps the title in view in a wide window.
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height / 2 + 10,
            ),
            child: CoverArt(urls: urls, bottomGap: 10, onEnlarge: enlarge),
          ),
          widget.child,
        ],
      );
    }
    final side = MediaQuery.textScalerOf(context).scale(einkBodyFontSize * 6);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 16,
      children: [
        SizedBox.square(
          dimension: side,
          child: CoverArt(urls: urls, onEnlarge: enlarge),
        ),
        Expanded(child: widget.child),
      ],
    );
  }

  static Future<void> _enlarge(BuildContext context, List<String> urls) async {
    // The second click of a double click would otherwise close it at once.
    final arming = Timer(doubleTapGuard, () {});
    try {
      await showEinkDialog<void>(
        context: context,
        builder: (context) => Semantics(
          button: true,
          label: context.strings.close,
          child: MouseRegion(
            cursor: SystemMouseCursors.zoomOut,
            child: GestureDetector(
              onTap: () {
                if (!arming.isActive) Navigator.pop(context);
              },
              child: ColoredBox(
                color: Colors.white,
                // A smoothed edge lets the page show through at the window's
                // border.
                isAntiAlias: false,
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Center(child: CoverArt.whole(urls: urls)),
                ),
              ),
            ),
          ),
        ),
      );
    } finally {
      arming.cancel();
    }
  }
}

class CoverArt extends StatelessWidget {
  const CoverArt({
    super.key,
    required this.urls,
    this.bottomGap = 0,
    this.onEnlarge,
  }) : whole = false;

  // Never past its own pixels, so a small image does not blur.
  const CoverArt.whole({super.key, required this.urls})
    : bottomGap = 0,
      whole = true,
      onEnlarge = null;

  final List<String> urls;
  final double bottomGap;
  final bool whole;
  final ValueChanged<List<String>>? onEnlarge;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final side = math.min(bounds.maxWidth, bounds.maxHeight - bottomGap);
      if (side < 1) return const SizedBox.shrink();
      final pixelRatio = MediaQuery.devicePixelRatioOf(context);
      Widget cover(int index) {
        final original = CoverImage(urls[index], scale: pixelRatio);
        final image = whole
            ? original.enlarged(bounds.biggest, pixelRatio)
            : original.resized(side, pixelRatio);
        return Image(
          image: image,
          width: whole ? null : side,
          height: whole ? null : side,
          fit: whole ? null : BoxFit.cover,
          // Drawn one to one, a whole image only blurs when filtered off the
          // pixel grid.
          filterQuality: whole ? FilterQuality.none : FilterQuality.medium,
          excludeFromSemantics: true,
          frameBuilder: (context, child, frame, synchronous) {
            // A whole image has no size until it loads, so its frame would
            // be a dot.
            if (whole && frame == null) return child;
            Widget shown = DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: const BoxDecoration(
                border: Border.fromBorderSide(BorderSide()),
              ),
              child: ColorFiltered(colorFilter: coverGrayscale, child: child),
            );
            final enlarge = onEnlarge;
            // Only an image on screen can be enlarged, and the zoom starts
            // from it rather than from a cover that failed before it. The
            // zoom never goes past an image's own pixels, so one smaller
            // than this box would only shrink there.
            if (child case RawImage(image: final decoded?)
                when enlarge != null &&
                    math.max(decoded.width, decoded.height) >= image.width!) {
              shown = Semantics(
                container: true,
                button: true,
                label: context.strings.enlargeCover,
                child: MouseRegion(
                  cursor: SystemMouseCursors.zoomIn,
                  child: GestureDetector(
                    onTap: () => enlarge(urls.sublist(index)),
                    child: shown,
                  ),
                ),
              );
            }
            return Padding(
              padding: EdgeInsets.only(bottom: bottomGap),
              child: shown,
            );
          },
          errorBuilder: (context, error, stack) => index + 1 < urls.length
              ? cover(index + 1)
              : const SizedBox.shrink(),
        );
      }

      return cover(0);
    },
  );
}

class _SkipControl extends StatelessWidget {
  const _SkipControl({
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  final IconData icon;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: onPressed,
      style: const ButtonStyle(
        // Narrow e-ink phones need the room for "−15 s" in large text.
        padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 4)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          SizedBox.square(
            dimension: _playControlSize,
            child: Container(
              margin: const EdgeInsets.all(8),
              decoration: const ShapeDecoration(
                shape: CircleBorder(side: BorderSide(width: 2)),
              ),
              child: Icon(icon, size: 30),
            ),
          ),
          Text(label, textAlign: TextAlign.center, style: buttonLabelStyle),
        ],
      ),
    );
  }
}

String? _waitingText(
  AppLocalizations strings,
  PlaybackActions playback,
  Episode episode,
) {
  if (playback.playing(episode.id)) return null;
  if (playback.services.player.checkingPosition != null) {
    return strings.checkingPosition;
  }
  return playback.loading(episode.id) ? strings.loadingPlayback : null;
}

String playLabel(
  BuildContext context,
  PlaybackActions playback,
  Episode episode, {
  bool showPosition = false,
}) {
  final strings = context.strings;
  if (playback.services.player.checkingPosition == episode.id) {
    return strings.checkingPosition;
  }
  if (playback.playing(episode.id)) return strings.pause;
  if (playback.loading(episode.id)) return strings.loadingPlayback;
  if (showPosition) {
    final state = playback.services.library.stateOf(episode.id);
    final position = state.resumePosition;
    if (position > Duration.zero) {
      return strings.playFrom(positionText(position));
    }
  }
  return strings.play;
}

class _PlayerOption extends StatelessWidget {
  const _PlayerOption({
    required this.title,
    required this.value,
    this.selected = false,
    required this.onPressed,
  });

  final String title;
  final String value;
  final bool selected;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => OutlinedButton(
    onPressed: onPressed,
    style: choiceButtonStyle(selected: selected).copyWith(
      minimumSize: const WidgetStatePropertyAll(Size(48, 64)),
      padding: const WidgetStatePropertyAll(EdgeInsets.all(6)),
    ),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(title, style: detailStyle, textAlign: TextAlign.center),
        Text(
          value,
          style: buttonLabelStyle.copyWith(fontWeight: FontWeight.w700),
          textAlign: TextAlign.center,
        ),
      ],
    ),
  );
}

class DesktopPlayer extends StatelessWidget {
  const DesktopPlayer({
    super.key,
    required this.playback,
    required this.onEpisode,
  });

  final PlaybackActions playback;
  final ValueChanged<Episode> onEpisode;

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final services = playback.services;
    final settings = services.settings;
    final episode = playback.target;
    final playing = episode != null && playback.playing(episode.id);
    final podcast = episode == null
        ? null
        : services.library.podcast(episode.podcastId);
    final scaler = MediaQuery.textScalerOf(context);
    final covers = coverUrls(episode, podcast);
    final seekUnavailable = playback.seekUnavailable;
    final status = episode == null
        ? null
        : seekUnavailable
        ? strings.seekUnavailable
        : _waitingText(strings, playback, episode);
    Widget button(
      String label,
      String tooltip, {
      required IconData icon,
      required VoidCallback? onPressed,
      bool primary = false,
      List<String> alternatives = const [],
    }) => Tooltip(
      message: tooltip,
      child: EinkButton(
        label,
        icon: icon,
        primary: primary,
        minHeight: 56,
        alternatives: alternatives,
        onPressed: onPressed,
      ),
    );
    final speed = settings.showSpeedAndSleep;
    final buttons = [
      button(
        strings.skipBackValue(settings.skipBackSeconds),
        withKeys(strings.skipBack, '←'),
        icon: Icons.fast_rewind,
        onPressed: episode == null ? null : playback.skipBack,
      ),
      button(
        playing ? strings.pause : strings.play,
        withKeys(strings.shortcutPlayPause, strings.keySpace),
        icon: playing ? Icons.pause : Icons.play_arrow,
        primary: true,
        alternatives: [strings.play, strings.pause],
        onPressed: episode == null ? null : () => playback.toggle(),
      ),
      button(
        strings.skipForwardValue(settings.skipForwardSeconds),
        withKeys(strings.skipForward, '→'),
        icon: Icons.fast_forward,
        onPressed: episode == null ? null : playback.skipForward,
      ),
      if (speed)
        EinkButton(
          strings.desktopSpeed(speedText(strings, services.player.speed)),
          minHeight: 56,
          onPressed: () => showSpeedChoices(context, playback),
        ),
    ];
    final heading = Row(
      spacing: 10,
      children: [
        if (covers.isNotEmpty)
          SizedBox.square(
            dimension: scaler.scale(42),
            child: CoverArt(urls: covers),
          ),
        Expanded(
          child: episode == null
              ? Text(strings.noPlayback, style: detailStyle)
              : TextButton(
                  style: const ButtonStyle(
                    alignment: AlignmentDirectional.centerStart,
                    padding: WidgetStatePropertyAll(EdgeInsets.all(4)),
                  ),
                  onPressed: () => onEpisode(episode),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      UnderlinedText(
                        episode.title,
                        style: buttonLabelStyle.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Semantics(
                        container: seekUnavailable,
                        liveRegion: seekUnavailable,
                        child: Text(
                          status ?? podcast?.title ?? '',
                          style: detailStyle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
        ),
      ],
    );
    return DecoratedBox(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(width: 2)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 4,
          children: [
            if (services.player.lastPlaybackError != null || playback.failed)
              PlaybackProblem(playback: playback),
            if (episode != null)
              PlaybackTimeline(
                key: ValueKey(episode.id),
                playback: playback,
                episode: episode,
                inline: true,
              ),
            Row(
              spacing: 8,
              children: [
                Expanded(child: heading),
                ...buttons,
              ],
            ),
          ],
        ),
      ),
    );
  }
}

Future<void> showSpeedChoices(
  BuildContext context,
  PlaybackActions playback,
) async {
  final strings = context.strings;
  const values = [0.8, 1.0, 1.1, 1.2, 1.3, 1.5, 1.7, 2.0];
  playback.refreshTime();
  final result = await showChoices(
    context,
    title: strings.speed,
    message: strings.speedHelp,
    choices: [
      for (final value in values)
        (
          value: value,
          label: speedText(strings, value),
          selected: playback.services.player.speed == value,
        ),
    ],
  );
  if (result != null) await playback.speed(result);
}

enum _SleepChoice {
  off(null),
  quarter(15),
  half(30),
  threeQuarters(45),
  hour(60),
  end(null);

  const _SleepChoice(this.minutes);
  final int? minutes;
}

Future<void> _showSleepChoices(
  BuildContext context,
  PlaybackActions playback,
) async {
  final strings = context.strings;
  final player = playback.services.player;
  final deadline = player.sleepDeadline;
  final endTime = deadline == null ? null : clockText(strings, deadline);
  final message = player.sleepAtEndOfEpisode
      ? strings.sleepEndHelp
      : (endTime == null
            ? strings.sleepOffHelp
            : strings.sleepUntilHelp(endTime));
  playback.refreshTime();
  final result = await showChoices(
    context,
    title: strings.sleep,
    message: message,
    choices: [
      for (final choice in _SleepChoice.values)
        (
          value: choice,
          label: switch (choice) {
            _SleepChoice.off => strings.sleepOff,
            _SleepChoice.end => strings.sleepEndOfEpisode,
            _ => strings.minutes(choice.minutes!),
          },
          selected: switch (choice) {
            _SleepChoice.off => !player.sleepAtEndOfEpisode && deadline == null,
            _SleepChoice.end => player.sleepAtEndOfEpisode,
            _ => player.sleepDuration?.inMinutes == choice.minutes,
          },
        ),
    ],
  );
  if (result != null) {
    await playback.setSleep(
      minutes: result.minutes,
      endOfEpisode: result == _SleepChoice.end,
    );
  }
}

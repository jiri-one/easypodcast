import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import 'eink_widgets.dart';
import 'episode_text.dart';
import 'playback_actions.dart';

class PlaybackPositionView extends StatefulWidget {
  const PlaybackPositionView({
    super.key,
    required this.playback,
    required this.episode,
    required this.builder,
    this.sparse = false,
  });

  final PlaybackActions playback;
  final Episode episode;
  final bool sparse;
  final Widget Function(BuildContext, Duration, Duration?) builder;

  @override
  State<PlaybackPositionView> createState() => _PlaybackPositionViewState();
}

class _PlaybackPositionViewState extends State<PlaybackPositionView>
    with WidgetsBindingObserver {
  late (Duration, Duration?) _time;
  Timer? _timer;

  late final _playback = widget.playback;
  late final _player = _playback.services.player;

  bool get _isCurrent => _player.current?.id == widget.episode.id;

  (Duration, Duration?) _read() {
    final state = _playback.services.library.stateOf(widget.episode.id);
    final duration = episodeDuration(widget.episode, state);
    return _isCurrent
        ? (_player.position.value, _player.duration ?? duration)
        : (state.resumePosition, duration);
  }

  @override
  void initState() {
    super.initState();
    _time = _read();
    WidgetsBinding.instance.addObserver(this);
    _player.addListener(_playerChanged);
    _player.position.addListener(_positionChanged);
    _playback.interaction.addListener(_sample);
    _schedule();
  }

  void _sample() {
    if (!mounted) return;
    final next = _read();
    if (next != _time) setState(() => _time = next);
  }

  void _positionChanged() {
    if (!widget.sparse || !_playback.playing(widget.episode.id)) {
      _sample();
    }
  }

  void _playerChanged() {
    _schedule();
    scheduleMicrotask(_sample);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _schedule();
    if (state == AppLifecycleState.resumed) _sample();
  }

  void _schedule() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (widget.sparse &&
        _playback.playing(widget.episode.id) &&
        (lifecycle == null ||
            lifecycle == AppLifecycleState.resumed ||
            lifecycle == AppLifecycleState.inactive)) {
      _timer ??= Timer.periodic(const Duration(seconds: 10), (_) => _sample());
    } else {
      _stopTimer();
    }
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void dispose() {
    _player.removeListener(_playerChanged);
    _player.position.removeListener(_positionChanged);
    _playback.interaction.removeListener(_sample);
    WidgetsBinding.instance.removeObserver(this);
    _stopTimer();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final (position, duration) = _isCurrent ? _time : _read();
    return RepaintBoundary(child: widget.builder(context, position, duration));
  }
}

class PlaybackTimeline extends StatefulWidget {
  const PlaybackTimeline({
    super.key,
    required this.playback,
    required this.episode,
    this.inline = false,
  });

  static const trackKey = ValueKey('seek-track');
  static const positionKey = ValueKey('playback-position');

  final PlaybackActions playback;
  final Episode episode;

  final bool inline;

  @override
  State<PlaybackTimeline> createState() => _PlaybackTimelineState();
}

class _PlaybackTimelineState extends State<PlaybackTimeline> {
  static const _trackInset = 9.0;
  Duration? _preview;
  Object? _previewOwner;

  void _drag(double x, double width, Duration duration) {
    final fraction = ((x - _trackInset) / math.max(1, width - 2 * _trackInset))
        .clamp(0.0, 1.0);
    // The player clamps a millisecond before the end; the preview must match it.
    final target = Duration(
      milliseconds: math.min(
        (duration.inMilliseconds * fraction).round(),
        duration.inMilliseconds - 1,
      ),
    );
    _previewOwner = null;
    if (_preview != target) setState(() => _preview = target);
  }

  void _cancel() {
    _previewOwner = null;
    if (_preview != null) setState(() => _preview = null);
  }

  void _seek() {
    final target = _preview;
    final playback = widget.playback;
    final id = widget.episode.id;
    if (target == null) {
      if (!playback.canSeek(id)) playback.showSeekUnavailable();
      return;
    }
    // Until the player adopts the target, the track would show an older time.
    final owner = _previewOwner = Object();
    final position = playback.services.player.position;
    void release() {
      if (mounted && identical(_previewOwner, owner)) _cancel();
    }

    void adopt() {
      if (position.value == target) release();
    }

    position.addListener(adopt);
    adopt();
    unawaited(
      playback.seekTo(id, target).whenComplete(() {
        position.removeListener(adopt);
        release();
      }),
    );
  }

  @override
  Widget build(BuildContext context) => PlaybackPositionView(
    playback: widget.playback,
    episode: widget.episode,
    builder: (context, elapsed, duration) {
      final known = duration != null && duration > Duration.zero;
      final canSeek = known && widget.playback.canSeek(widget.episode.id);
      final displayed = _preview ?? elapsed;
      final remaining = known
          ? (displayed >= duration ? Duration.zero : duration - displayed)
          : null;
      const step = Duration(seconds: 10);
      final earlier = displayed < step ? Duration.zero : displayed - step;
      final later = known && displayed + step > duration
          ? duration
          : displayed + step;
      final track = LayoutBuilder(
        builder: (context, bounds) => Semantics(
          slider: true,
          enabled: canSeek,
          label: context.strings.seekPlayback,
          value: positionText(displayed, padMinutes: true),
          decreasedValue: canSeek
              ? positionText(earlier, padMinutes: true)
              : null,
          increasedValue: canSeek
              ? positionText(later, padMinutes: true)
              : null,
          onDecrease: canSeek
              ? () => widget.playback.seekBy(widget.episode.id, -step)
              : null,
          onIncrease: canSeek
              ? () => widget.playback.seekBy(widget.episode.id, step)
              : null,
          child: Listener(
            onPointerCancel: (_) => _cancel(),
            child: RawGestureDetector(
              key: PlaybackTimeline.trackKey,
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              gestures: {
                HorizontalDragGestureRecognizer:
                    GestureRecognizerFactoryWithHandlers<
                      HorizontalDragGestureRecognizer
                    >(
                      () =>
                          HorizontalDragGestureRecognizer()
                            ..onlyAcceptDragOnThreshold = true,
                      (recognizer) {
                        void move(Offset position) {
                          if (canSeek) {
                            _drag(position.dx, bounds.maxWidth, duration);
                          }
                        }

                        recognizer.gestureSettings =
                            MediaQuery.maybeGestureSettingsOf(context);
                        recognizer.onStart = (details) =>
                            move(details.localPosition);
                        recognizer.onUpdate = (details) =>
                            move(details.localPosition);
                        recognizer.onEnd = (_) => _seek();
                        recognizer.onCancel = _cancel;
                      },
                    ),
              },
              child: SizedBox(
                width: double.infinity,
                height: 48,
                child: CustomPaint(
                  painter: _SeekTrack(
                    playedFraction(displayed, duration),
                    inset: _trackInset,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final position = positionText(displayed, padMinutes: true);
      final left = remaining == null
          ? '—'
          : '−${positionText(remaining, padMinutes: true)}';
      if (widget.inline) {
        // Each time keeps the width of its longest value, so the track stays put.
        final longest = known ? positionText(duration, padMinutes: true) : '';
        Widget time(String text, String widest, {Key? key}) => IndexedStack(
          alignment: AlignmentDirectional.centerEnd,
          index: 1,
          children: [
            Text(widest, style: _inlineTimeStyle),
            Text(text, key: key, style: _inlineTimeStyle),
          ],
        );
        return Row(
          spacing: 8,
          children: [
            time(position, longest, key: PlaybackTimeline.positionKey),
            Expanded(child: track),
            time(left, known ? '−$longest' : ''),
          ],
        );
      }
      return Column(
        children: [
          track,
          // Both times keep their full width so hour-long values never wrap.
          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 8,
              children: [
                Text(
                  position,
                  key: PlaybackTimeline.positionKey,
                  style: rowTitleStyle,
                ),
                Text(left, style: rowTitleStyle),
              ],
            ),
          ),
        ],
      );
    },
  );
}

final _inlineTimeStyle = detailStyle.copyWith(
  fontFeatures: const [FontFeature.tabularFigures()],
);

class _SeekTrack extends CustomPainter {
  const _SeekTrack(this.fraction, {required this.inset});

  final double fraction;
  final double inset;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= inset * 2) return;
    final track = Rect.fromLTWH(
      inset,
      size.height / 2 - 4,
      size.width - inset * 2,
      8,
    );
    final outline = RRect.fromRectAndRadius(track, const Radius.circular(4));
    final thumb = Offset(track.left + track.width * fraction, track.center.dy);
    final black = Paint()..color = Colors.black;
    canvas.save();
    canvas.clipRRect(outline);
    canvas.drawRect(
      Rect.fromLTRB(track.left, track.top, thumb.dx, track.bottom),
      black,
    );
    canvas.restore();
    canvas.drawRRect(outline, Paint()..style = PaintingStyle.stroke);
    canvas.drawCircle(thumb, 9, Paint()..color = Colors.white);
    canvas.drawCircle(thumb, 7, black);
  }

  @override
  bool shouldRepaint(_SeekTrack oldDelegate) =>
      fraction != oldDelegate.fraction;
}

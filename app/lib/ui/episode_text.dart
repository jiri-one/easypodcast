import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../core/downloads.dart';
import '../core/models.dart';
import '../l10n/app_localizations.dart';
import 'eink_widgets.dart';

const metadataSeparator = ' · ';

String positionText(Duration position, {bool padMinutes = false}) {
  final minutes = position.inMinutes.remainder(60);
  final seconds = position.inSeconds.remainder(60).toString().padLeft(2, '0');
  if (position.inHours == 0) {
    final minuteText = padMinutes
        ? minutes.toString().padLeft(2, '0')
        : minutes;
    return '$minuteText:$seconds';
  }
  return '${position.inHours}:${minutes.toString().padLeft(2, '0')}:$seconds';
}

int durationMinutes(Duration duration) =>
    duration.isNegative ? 0 : (duration.inMilliseconds + 59999) ~/ 60000;

String minuteLength(AppLocalizations strings, Duration duration) {
  final minutes = durationMinutes(duration);
  if (minutes < 60) return strings.minutes(minutes);
  final hours = minutes ~/ 60;
  final rest = minutes % 60;
  return rest == 0 ? strings.hours(hours) : strings.hoursMinutes(hours, rest);
}

String playbackTime(
  AppLocalizations strings,
  Duration position,
  Duration? duration, {
  bool showTotal = false,
}) {
  if (duration == null || position > duration) {
    return position == Duration.zero
        ? strings.stateInProgress
        : strings.elapsed(
            minuteLength(strings, Duration(minutes: position.inMinutes)),
          );
  }
  final remaining = minuteLength(strings, duration - position);
  if (!showTotal) return strings.remaining(remaining);
  return strings.remainingOfTotal(remaining, minuteLength(strings, duration));
}

String speedText(AppLocalizations strings, double speed) =>
    strings.speedValue(NumberFormat('0.0#', strings.localeName).format(speed));

String episodeStatusText(
  AppLocalizations strings,
  Episode episode,
  EpisodeState state,
  Duration? duration, {
  required bool playing,
  bool showTotal = false,
}) => switch ((playing, state.status, state.isInProgress)) {
  (true, _, _) => strings.statePlaying,
  (_, EpisodeStatus.played, _) => strings.statePlayed,
  (_, EpisodeStatus.dismissed, _) => strings.stateDismissed,
  (_, _, true) => playbackTime(
    strings,
    state.resumePosition,
    duration,
    showTotal: showTotal,
  ),
  _ => [
    labelledNew(episode, state) ? strings.stateNew : strings.stateUnplayed,
    if (showTotal && duration != null) minuteLength(strings, duration),
  ].join(metadataSeparator),
};

String clockText(AppLocalizations strings, DateTime time) =>
    DateFormat('H:mm', strings.localeName).format(time.toLocal());

String dateText(AppLocalizations strings, DateTime time) {
  final date = time.toLocal();
  return strings.localeName == 'cs'
      ? strings.shortDate(date.day, date.month)
      : DateFormat.MMMd(strings.localeName).format(date);
}

String fullDateText(AppLocalizations strings, DateTime time) =>
    DateFormat.yMMMd(strings.localeName).format(time.toLocal());

String dayGroup(AppLocalizations strings, DateTime? time) {
  if (time == null) return strings.noDate;
  final now = DateTime.now();
  final day = DateUtils.dateOnly(time.toLocal());
  if (day == DateUtils.dateOnly(now)) return strings.today;
  if (day == DateTime(now.year, now.month, now.day - 1)) {
    return strings.yesterday;
  }
  final weekday = DateFormat.E(strings.localeName).format(day);
  return strings.olderDay(
    weekday[0].toUpperCase() + weekday.substring(1),
    dateText(strings, day),
  );
}

String bytesText(AppLocalizations strings, int bytes) {
  if (bytes == 0) return strings.megabytes('0');
  final number = NumberFormat('0.#', strings.localeName);
  if (bytes >= 1000000000) {
    return strings.gigabytes(number.format(bytes / 1000000000));
  }
  if (bytes >= 1000000) {
    return strings.megabytes(number.format(bytes / 1000000));
  }
  return strings.kilobytes(number.format(bytes / 1000));
}

String? downloadStateText(AppLocalizations strings, DownloadDisplay download) =>
    switch (download.status) {
      DownloadStatus.queued =>
        download.waitingForWifi
            ? strings.stateWaitingForWifi
            : strings.stateWaitingForDownload,
      DownloadStatus.running => strings.stateDownloading(download.percent),
      _ => null,
    };

typedef EpisodeMarker = ({IconData icon, String label});

EpisodeMarker? watchMarker(
  AppLocalizations strings,
  WatchEpisodes? watch,
  EpisodeState state,
) {
  if (watch == null || state.isFinished) return null;
  if (watch.downloaded.contains(state.episodeId)) {
    return (icon: Icons.watch, label: strings.stateOnWatch);
  }
  if (watch.picked.contains(state.episodeId)) {
    return (icon: Icons.watch_outlined, label: strings.stateWaitingForWatch);
  }
  return null;
}

Text metadataLine(String first, Iterable<String> rest, {bool bold = false}) =>
    Text.rich(
      TextSpan(
        children: [
          TextSpan(
            text: first,
            style: bold ? const TextStyle(fontWeight: FontWeight.w700) : null,
          ),
          for (final text in rest) TextSpan(text: '$metadataSeparator$text'),
        ],
      ),
      style: metadataStyle,
    );

class EpisodeMetadata extends StatelessWidget {
  const EpisodeMetadata({
    super.key,
    required this.text,
    required this.watch,
    this.downloaded = false,
    this.remaining = false,
    this.inverted = false,
    this.showWatchLabel = false,
    this.labelStyle = metadataStyle,
  });

  final Text? text;
  final EpisodeMarker? watch;
  final bool downloaded;
  final bool remaining;
  final bool inverted;
  final bool showWatchLabel;
  final TextStyle labelStyle;

  @override
  Widget build(BuildContext context) {
    const iconSize = 16.0;
    const gap = 4.0;
    final color = inverted ? Colors.white : Colors.black;
    final markers = [
      if (downloaded)
        (icon: Icons.download_outlined, label: context.strings.stateDownloaded),
      ?watch,
    ];
    Widget line(bool labels, {bool wrapWatch = false}) => Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      spacing: gap,
      children: [
        if (remaining) Icon(Icons.schedule, size: iconSize, color: color),
        if (text case final text?) Flexible(child: text),
        for (final marker in markers)
          if (!wrapWatch || marker != watch) ...[
            Icon(
              marker.icon,
              size: iconSize,
              color: color,
              semanticLabel: labels ? null : marker.label,
            ),
            if (labels) Text(marker.label, style: labelStyle),
          ],
      ],
    );

    if (markers.isEmpty) return remaining ? line(false) : text!;
    return LayoutBuilder(
      builder: (context, bounds) {
        final painter = TextPainter(
          text: TextSpan(
            style: DefaultTextStyle.of(context).style.merge(labelStyle),
            children: [
              if (text case final text?)
                text.textSpan ?? TextSpan(text: text.data, style: text.style),
              for (final marker in markers) TextSpan(text: marker.label),
            ],
          ),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        final width =
            painter.width +
            markers.length * (iconSize + 2 * gap) +
            (remaining ? iconSize + gap : 0);
        painter.dispose();
        if (width <= bounds.maxWidth) return line(true);
        if (showWatchLabel && watch != null) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              line(false, wrapWatch: true),
              Row(
                spacing: gap,
                children: [
                  Icon(watch!.icon, size: iconSize, color: color),
                  Flexible(child: Text(watch!.label, style: labelStyle)),
                ],
              ),
            ],
          );
        }
        return line(false);
      },
    );
  }
}

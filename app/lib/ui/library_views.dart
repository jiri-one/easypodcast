import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/downloads.dart';
import '../core/models.dart';
import '../core/services.dart';
import '../core/sync.dart';
import 'cover_image.dart';
import 'eink_widgets.dart';
import 'episode_queue.dart';
import 'episode_text.dart';
import 'playback_actions.dart';
import 'theme.dart';

enum LibrarySection {
  inProgress,
  queue,
  newEpisodes,
  podcasts,
  search,
  downloads,
  settings;

  String label(BuildContext context) => switch (this) {
    inProgress => context.strings.inProgress,
    queue => context.strings.queue,
    newEpisodes => context.strings.newEpisodes,
    podcasts => context.strings.podcasts,
    search => context.strings.search,
    downloads => context.strings.downloads,
    settings => context.strings.settings,
  };
}

enum EpisodeListKind {
  inProgress,
  queue,
  newEpisodes,
  podcast,
  search,
  downloads,
}

String? syncProblem(BuildContext context, SyncStatus status) =>
    switch (status.phase) {
      SyncPhase.offline => context.strings.offline,
      SyncPhase.error => context.strings.syncError,
      _ => null,
    };

bool loadingLibrary(AppServices services) {
  final status = services.sync.status.value;
  return status.syncing &&
      status.lastSuccess == null &&
      status.phase == SyncPhase.idle &&
      services.library.podcasts.isEmpty;
}

class ListProblems extends StatelessWidget {
  const ListProblems(this.sync, {super.key});

  final SyncService sync;

  @override
  Widget build(BuildContext context) {
    if (sync.isLocal) return const SizedBox.shrink();
    final problem = syncProblem(context, sync.status.value);
    return problem == null
        ? const SizedBox.shrink()
        : EinkError(problem, inset: true);
  }
}

Widget listHeading(String text) => Padding(
  padding: const EdgeInsets.fromLTRB(12, 8, 12, 2),
  child: sectionHeading(text),
);

Widget sectionHeading(String text) => Semantics(
  header: true,
  child: Text(text, style: detailStyle.copyWith(fontWeight: FontWeight.w700)),
);

Widget rowError(String message) => Padding(
  padding: const EdgeInsets.only(top: 4),
  child: DefaultTextStyle.merge(
    style: detailStyle,
    child: EinkError(message, liveRegion: false),
  ),
);

// Ids, since the library may hand out new objects for the same row.
class EpisodeRowKey extends GlobalObjectKey {
  const EpisodeRowKey(int super.value);
}

class PodcastRowKey extends GlobalObjectKey {
  const PodcastRowKey(int super.value);
}

Widget _withRowMenu({
  Key? key,
  required VoidCallback onMenu,
  required String hint,
  required Widget child,
  bool holdToOpen = true,
}) => CallbackShortcuts(
  key: key,
  bindings: {
    const SingleActivator(LogicalKeyboardKey.f10, shift: true): onMenu,
    const SingleActivator(LogicalKeyboardKey.contextMenu): onMenu,
  },
  child: Semantics(
    onLongPress: onMenu,
    onLongPressHint: hint,
    child: GestureDetector(
      excludeFromSemantics: true,
      onLongPress: holdToOpen ? onMenu : null,
      onSecondaryTap: onMenu,
      child: child,
    ),
  ),
);

class EpisodeList extends StatelessWidget {
  const EpisodeList({
    super.key,
    required this.kind,
    required this.episodes,
    required this.playback,
    required this.onOpen,
    required this.onMenu,
    this.onRefresh,
    this.actions = const [],
    this.headerSlivers = const [],
    this.footer = const [],
    this.status,
    this.descriptionMatchesFrom,
    this.desktop = false,
    this.selectedId,
    this.emptyMessage,
    this.fileSizes = const {},
  });

  final EpisodeListKind kind;
  final List<Episode> episodes;
  final PlaybackActions playback;
  final ValueChanged<Episode> onOpen;
  final ValueChanged<Episode> onMenu;
  final VoidCallback? onRefresh;
  final List<Widget> actions;
  final List<Widget> headerSlivers;
  final List<Widget> footer;
  final Widget? status;
  final int? descriptionMatchesFrom;
  final bool desktop;
  final int? selectedId;
  final String? emptyMessage;
  final Map<int, int?> fileSizes;

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final library = playback.services.library;
    final problem = ListProblems(playback.services.sync);
    final loading = episodes.isEmpty && loadingLibrary(playback.services);
    if (kind == EpisodeListKind.queue) {
      return EpisodeQueue(
        key: key ?? PageStorageKey(kind),
        library: library,
        episodes: episodes,
        header: problem,
        emptyMessage: loading ? strings.syncLoading : strings.queueEmpty,
        onMenu: onMenu,
        rowBuilder: (context, episode, index, lifted) =>
            _episodeRow(context, episode, index, queued: true, lifted: lifted),
      );
    }
    final queued = switch (kind) {
      EpisodeListKind.podcast ||
      EpisodeListKind.search ||
      EpisodeListKind.newEpisodes =>
        library.projectedQueue.map((episode) => episode.id).toSet(),
      _ => const <int>{},
    };
    final podcastId = episodes.firstOrNull?.podcastId;
    final podcast = podcastId == null ? null : library.podcast(podcastId);
    final covers = kind == EpisodeListKind.podcast && podcastId != null
        ? library
              .episodesOf(podcastId)
              .map((episode) => ownCoverUrl(episode, podcast))
        : const <String?>[];
    // A column of one picture would say nothing.
    final first = covers.firstOrNull;
    final images = covers.any((cover) => cover != first);
    final refresh = onRefresh;
    final list = CustomScrollView(
      key: key ?? PageStorageKey(kind),
      slivers: [
        SliverToBoxAdapter(child: problem),
        for (final action in actions) SliverToBoxAdapter(child: action),
        ...headerSlivers,
        if (episodes.isEmpty && status == null)
          SliverToBoxAdapter(
            child: PageMessage(
              emptyMessage ??
                  (loading
                      ? strings.syncLoading
                      : switch (kind) {
                          EpisodeListKind.inProgress => strings.inProgressEmpty,
                          EpisodeListKind.queue => strings.queueEmpty,
                          EpisodeListKind.newEpisodes => strings.newEmpty,
                          EpisodeListKind.podcast => strings.podcastEmpty,
                          EpisodeListKind.search => strings.noMatchingEpisodes,
                          EpisodeListKind.downloads => strings.downloadsEmpty,
                        }),
            ),
          ),
        SliverList.builder(
          itemCount: episodes.length,
          itemBuilder: (context, index) {
            final episode = episodes[index];
            final row = _episodeRow(
              context,
              episode,
              index,
              queued: queued.contains(episode.id),
              images: images,
            );
            final published = episode.publishedAt?.toLocal();
            final above = _dateAbove(index);
            final dateHeading = switch (kind) {
              EpisodeListKind.newEpisodes
                  when index == 0 || !DateUtils.isSameDay(published, above) =>
                dayGroup(strings, published),
              EpisodeListKind.podcast || EpisodeListKind.search
                  when published != null && published.year != above.year =>
                '${published.year}',
              _ => null,
            };
            final headings = [
              if (index == descriptionMatchesFrom) strings.foundInDescription,
              ?dateHeading,
            ];
            if (headings.isNotEmpty) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [...headings.map(listHeading), row],
              );
            }
            return row;
          },
        ),
        if (kind == EpisodeListKind.newEpisodes && !loading)
          SliverToBoxAdapter(
            child: PageMessage(strings.olderEpisodesInPodcasts),
          ),
        if (status case final Widget status) SliverToBoxAdapter(child: status),
        for (final widget in footer) SliverToBoxAdapter(child: widget),
      ],
    );
    return refresh == null
        ? list
        : _PullToRefresh(onRefresh: refresh, child: list);
  }

  DateTime _dateAbove(int index) {
    while (index > 0 && index != descriptionMatchesFrom) {
      if (episodes[--index].publishedAt case final published?) {
        return published.toLocal();
      }
    }
    // A date with no year above it means this year.
    return DateTime.now();
  }

  Widget _episodeRow(
    BuildContext context,
    Episode episode,
    int index, {
    required bool queued,
    bool lifted = false,
    bool images = false,
  }) {
    final strings = context.strings;
    final library = playback.services.library;
    final state = library.stateOf(episode.id);
    final playing = playback.playing(episode.id);
    final duration = episodeDuration(episode, state);
    final length = duration == null ? null : minuteLength(strings, duration);
    final podcast = library.podcast(episode.podcastId);
    final showPodcast = kind != EpisodeListKind.podcast;
    final boldNew =
        (kind == EpisodeListKind.podcast || kind == EpisodeListKind.search) &&
        labelledNew(episode, state);
    final hasRemainingTime =
        !playing &&
        state.isInProgress &&
        duration != null &&
        state.resumePosition <= duration;
    final status = episodeStatusText(
      strings,
      episode,
      state,
      duration,
      playing: playing,
    );

    final row = desktop ? EpisodeRowKey(episode.id) : ValueKey(episode.id);
    Widget buildRow(BuildContext context, DownloadDisplay download) {
      final downloadText = downloadStateText(strings, download);
      final downloaded = download.status == DownloadStatus.done;
      final inverted = lifted || (desktop && episode.id == selectedId);
      final parts = switch (kind) {
        EpisodeListKind.inProgress => [status, ?downloadText],
        EpisodeListKind.queue => [
          status,
          if (state.isNew && !playing && length != null) length,
          ?downloadText,
        ],
        EpisodeListKind.newEpisodes => [
          if (playing) status,
          ?length,
          if (queued) strings.stateInQueue,
          ?downloadText,
        ],
        EpisodeListKind.podcast || EpisodeListKind.search => [
          status,
          if (episode.publishedAt case final DateTime date)
            dateText(strings, date),
          if (queued) strings.stateInQueue,
          ?downloadText,
        ],
        EpisodeListKind.downloads when downloaded => [
          status,
          if (fileSizes[episode.id] case final int bytes)
            bytesText(strings, bytes),
        ],
        EpisodeListKind.downloads => [?downloadText],
      };
      final content = EinkRow(
        key: row,
        title: kind == EpisodeListKind.queue
            ? strings.numberedTitle(index + 1, episode.title)
            : episode.title,
        leading: images
            ? CoverThumbnail([
                if (ownCoverUrl(episode, podcast) case final own?)
                  EpisodeThumbnail(playback.services.api, episode.id, own),
                ?CoverImage.of(podcast?.imageUrl),
              ])
            : null,
        topAligned: images,
        overline: showPodcast && podcast != null
            ? _PodcastHeader(podcast)
            : null,
        selected: desktop ? episode.id == selectedId : null,
        lifted: lifted,
        desktop: desktop,
        onPressed: () => onOpen(episode),
        details: [
          if (parts.isNotEmpty || downloaded)
            _EpisodeMetadata(
              parts: parts,
              bold:
                  parts.isNotEmpty &&
                  ((playing && parts.first == status) || boldNew),
              remaining: hasRemainingTime && parts.firstOrNull == status,
              downloaded: downloaded,
              inverted: inverted,
            ),
          if (download.status == DownloadStatus.failed)
            rowError(strings.stateDownloadFailed),
        ],
      );
      return _withRowMenu(
        onMenu: () => onMenu(episode),
        hint: strings.episodeActions,
        holdToOpen: kind != EpisodeListKind.queue,
        child: content,
      );
    }

    if (!downloadsAvailable) return buildRow(context, noDownload);
    return DownloadStatusView(
      key: ValueKey(episode.id),
      services: playback.services,
      episodeId: episode.id,
      builder: buildRow,
    );
  }
}

class _PullToRefresh extends StatefulWidget {
  const _PullToRefresh({required this.onRefresh, required this.child});

  final VoidCallback onRefresh;
  final Widget child;

  @override
  State<_PullToRefresh> createState() => _PullToRefreshState();
}

class _PullToRefreshState extends State<_PullToRefresh> {
  // Android's SwipeRefreshLayout: 64 dp at drag rate 0.5.
  static const _refreshDistance = 128.0;
  double? _distance;

  bool _onScroll(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    switch (notification) {
      case ScrollStartNotification(:final metrics, :final dragDetails):
        _distance = dragDetails != null && metrics.extentBefore == 0 ? 0 : null;
      case ScrollUpdateNotification(:final scrollDelta?) when _distance != null:
        _distance = _distance! - scrollDelta;
      case OverscrollNotification(:final overscroll) when _distance != null:
        _distance = _distance! - overscroll;
      case ScrollEndNotification(:final dragDetails):
        final distance = _distance;
        _distance = null;
        if (dragDetails != null &&
            distance != null &&
            distance >= _refreshDistance) {
          widget.onRefresh();
        }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) =>
      NotificationListener<ScrollNotification>(
        onNotification: _onScroll,
        child: widget.child,
      );
}

class _EpisodeMetadata extends StatelessWidget {
  const _EpisodeMetadata({
    required this.parts,
    required this.bold,
    required this.remaining,
    required this.downloaded,
    required this.inverted,
  });

  final List<String> parts;
  final bool bold;
  final bool remaining;
  final bool downloaded;
  final bool inverted;

  @override
  Widget build(BuildContext context) {
    const iconSize = 16.0;
    const gap = 4.0;
    final first = parts.firstOrNull ?? '';
    final rest = parts.skip(1);
    final text = metadataLine(first, rest, bold: bold);
    final color = inverted ? Colors.white : Colors.black;
    final label = context.strings.stateDownloaded;
    Widget line(bool showLabel) => Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      spacing: gap,
      children: [
        if (remaining) Icon(Icons.schedule, size: iconSize, color: color),
        if (parts.isNotEmpty) Flexible(child: text),
        if (downloaded)
          Icon(
            Icons.download_outlined,
            size: iconSize,
            color: color,
            semanticLabel: showLabel ? null : label,
          ),
        if (showLabel) Text(label, style: metadataStyle),
      ],
    );

    if (!downloaded) return remaining ? line(false) : text;
    return LayoutBuilder(
      builder: (context, bounds) {
        final painter = TextPainter(
          text: TextSpan(
            style: DefaultTextStyle.of(context).style.merge(metadataStyle),
            children: [
              text.textSpan!,
              TextSpan(text: label),
            ],
          ),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout();
        final markerWidth = iconSize + gap;
        final labelWidth =
            painter.width + markerWidth + gap + (remaining ? markerWidth : 0);
        painter.dispose();
        return line(labelWidth <= bounds.maxWidth);
      },
    );
  }
}

class _PodcastHeader extends StatelessWidget {
  const _PodcastHeader(this.podcast);

  final Podcast podcast;

  @override
  Widget build(BuildContext context) {
    final name = Text(
      podcast.title,
      style: detailStyle.copyWith(fontWeight: FontWeight.w700),
    );
    final cover = CoverImage.of(podcast.imageUrl);
    if (cover == null) return name;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        spacing: 8,
        children: [
          CoverThumbnail([cover], side: 44),
          Expanded(child: name),
        ],
      ),
    );
  }
}

class CoverThumbnail extends StatelessWidget {
  const CoverThumbnail(this.covers, {super.key, this.side = 52});

  final List<CoverImage> covers;
  final double side;

  @override
  Widget build(BuildContext context) {
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    Widget cover(int index) => Image(
      image: covers[index].resized(side, pixelRatio),
      fit: BoxFit.cover,
      excludeFromSemantics: true,
      errorBuilder: (_, _, _) => index + 1 < covers.length
          ? cover(index + 1)
          : const SizedBox.shrink(),
    );
    return SizedBox.square(
      dimension: side,
      child: covers.isEmpty
          ? null
          : ColorFiltered(colorFilter: coverGrayscale, child: cover(0)),
    );
  }
}

class PodcastList extends StatelessWidget {
  const PodcastList({
    super.key,
    required this.playback,
    required this.onOpen,
    required this.onMenu,
    required this.onAdd,
    this.desktop = false,
    this.selectedId,
  });

  final PlaybackActions playback;
  final ValueChanged<Podcast> onOpen;
  final ValueChanged<Podcast> onMenu;
  final VoidCallback onAdd;
  final bool desktop;
  final int? selectedId;

  static List<Podcast> sorted(AppServices services, String locale) =>
      services.settings.alphabeticalPodcasts
      ? _alphabetical(services.library.podcasts, locale)
      : services.library.podcasts;

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final podcasts = sorted(playback.services, strings.localeName);
    return CustomScrollView(
      key: const PageStorageKey(LibrarySection.podcasts),
      slivers: [
        SliverToBoxAdapter(child: ListProblems(playback.services.sync)),
        SliverToBoxAdapter(
          child: EinkRow(
            title: strings.addPodcast,
            leading: const Icon(Icons.add),
            underlined: true,
            compact: true,
            onPressed: onAdd,
          ),
        ),
        if (podcasts.isEmpty)
          SliverToBoxAdapter(
            child: PageMessage(
              loadingLibrary(playback.services)
                  ? strings.syncLoading
                  : strings.podcastsEmpty,
            ),
          ),
        rows(
          podcasts,
          onOpen: onOpen,
          onMenu: onMenu,
          desktop: desktop,
          selectedId: selectedId,
        ),
      ],
    );
  }

  static Widget rows(
    List<Podcast> podcasts, {
    required ValueChanged<Podcast> onOpen,
    required ValueChanged<Podcast> onMenu,
    required bool desktop,
    int? selectedId,
  }) => SliverList.builder(
    itemCount: podcasts.length,
    itemBuilder: (context, index) {
      final podcast = podcasts[index];
      final strings = context.strings;
      return _withRowMenu(
        key: ValueKey(podcast.id),
        onMenu: () => onMenu(podcast),
        hint: strings.podcastActions,
        child: EinkRow(
          key: desktop ? PodcastRowKey(podcast.id) : null,
          title: podcast.title,
          leading: CoverThumbnail([?CoverImage.of(podcast.imageUrl)]),
          topAligned: true,
          desktop: desktop,
          selected: desktop ? podcast.id == selectedId : null,
          onPressed: () => onOpen(podcast),
          details: [
            Text(
              strings.playedCount(podcast.playedCount),
              style: metadataStyle,
            ),
            if (podcast.lastError?.isNotEmpty ?? false)
              rowError(strings.feedUnavailable),
          ],
        ),
      );
    },
  );
}

List<Podcast> _alphabetical(List<Podcast> podcasts, String locale) {
  if (locale != 'cs') {
    return podcasts.toList()
      ..sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
  }
  const alphabet = 'abcčdefgh|ijklmnopqrřsštuvwxyzž';
  const accents = {
    'á': 'a',
    'ď': 'd',
    'é': 'e',
    'ě': 'e',
    'í': 'i',
    'ň': 'n',
    'ó': 'o',
    'ť': 't',
    'ú': 'u',
    'ů': 'u',
    'ý': 'y',
  };
  List<int> key(String title) => [
    for (final rune in title.toLowerCase().replaceAll('ch', '|').runes)
      switch (alphabet.indexOf(
        accents[String.fromCharCode(rune)] ?? String.fromCharCode(rune),
      )) {
        -1 => rune < 97 ? rune : 200 + rune,
        final index => 100 + index,
      },
  ];

  final entries = [
    for (final podcast in podcasts) (podcast, key(podcast.title)),
  ];
  entries.sort((a, b) {
    final shared = a.$2.length < b.$2.length ? a.$2.length : b.$2.length;
    for (var index = 0; index < shared; index++) {
      final result = a.$2[index].compareTo(b.$2[index]);
      if (result != 0) return result;
    }
    final byLength = a.$2.length.compareTo(b.$2.length);
    return byLength == 0 ? a.$1.title.compareTo(b.$1.title) : byLength;
  });
  return [for (final entry in entries) entry.$1];
}

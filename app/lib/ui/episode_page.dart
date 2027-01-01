import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/downloads.dart';
import '../core/library.dart';
import '../core/models.dart';
import 'cover_image.dart';
import 'eink_widgets.dart';
import 'episode_actions.dart';
import 'episode_text.dart';
import 'plain_links.dart';
import 'playback_actions.dart';
import 'player_views.dart';
import 'theme.dart';

class EpisodePage extends StatefulWidget {
  const EpisodePage({
    super.key,
    required this.episode,
    required this.playback,
    required this.desktopPanel,
    this.badge,
  });

  final Episode episode;
  final PlaybackActions playback;
  final bool desktopPanel;

  /// Says why a PC panel shows an episode nobody selected.
  final String? badge;

  @override
  State<EpisodePage> createState() => _EpisodePageState();
}

class _EpisodePageState extends State<EpisodePage> with ActionTapGuard {
  (int, String?)? _descriptionSource;
  Future<String>? _description;
  String? _error;

  Episode get _episode => widget.episode;
  Library get _library => widget.playback.services.library;

  @override
  void initState() {
    super.initState();
    _onLibraryChanged();
    _library.addListener(_onLibraryChanged);
  }

  @override
  void dispose() {
    _library.removeListener(_onLibraryChanged);
    super.dispose();
  }

  void _onLibraryChanged() {
    final podcastId = _library.episode(_episode.id)?.podcastId;
    final source = podcastId == null
        ? null
        : (podcastId, _library.podcast(podcastId)?.episodesVersion);
    if (source == _descriptionSource) return;
    setState(() {
      _descriptionSource = source;
      _description = null;
    });
  }

  Future<void> _change(Future<void> Function() action) => guardAction(() async {
    if (_error != null) setState(() => _error = null);
    try {
      await action();
    } on Object catch (error) {
      if (mounted) setState(() => _error = actionError(context, error));
    }
  });

  @override
  Widget build(BuildContext context) {
    final actions = EpisodeActions(
      episode: _episode,
      playback: widget.playback,
    );
    return actions.watchDownload(
      context,
      (context, download) => _body(
        context,
        actions.options(context, download, reserveStateSlots: true),
        download,
      ),
    );
  }

  Widget _body(
    BuildContext context,
    List<EpisodeAction> actions,
    DownloadDisplay download,
  ) {
    final strings = context.strings;
    final episode = _episode;
    final id = episode.id;
    final description = _descriptionSource == null
        ? null
        : _description ??= _library.description(id);
    final playback = widget.playback;
    final state = _library.stateOf(id);
    final podcast = _library.podcast(episode.podcastId);
    final playing = playback.playing(id);
    final length = episodeDuration(episode, state);
    final meta = [
      if (episode.publishedAt case final DateTime time)
        strings.published(
          time.toLocal().year == DateTime.now().year
              ? dateText(strings, time)
              : fullDateText(strings, time),
        ),
      if (length != null) minuteLength(strings, length),
    ];
    final watch = watchMarker(strings, _library.watch, state);
    final subtitle = Text(
      episodeStatusText(
        strings,
        episode,
        state,
        length,
        playing: playing,
        showTotal: true,
      ),
      style: detailStyle.copyWith(fontWeight: playing ? FontWeight.w700 : null),
    );

    final desktop = widget.desktopPanel;
    final heading = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4,
      children: [
        if (widget.badge case final String badge)
          DecoratedBox(
            decoration: const BoxDecoration(color: Colors.black),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Text(
                badge,
                style: detailStyle.copyWith(
                  color: Colors.white,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        if (desktop && podcast != null) Text(podcast.title, style: detailStyle),
        Semantics(
          header: true,
          child: Text(episode.title, style: headingStyle),
        ),
        Stack(
          children: [
            if (length != null)
              Opacity(
                opacity: 0,
                child: Text(
                  playbackTime(strings, Duration.zero, length, showTotal: true),
                  style: detailStyle,
                ),
              ),
            if (watch == null)
              subtitle
            else
              EpisodeMetadata(
                text: subtitle,
                downloaded: download.status == DownloadStatus.done,
                watch: watch,
              ),
          ],
        ),
      ],
    );
    final covers = coverUrls(episode, podcast);
    final buttons = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: desktop ? 8 : 6,
      children: [
        for (final action in actions)
          action.button(
            () => unawaited(_change(() => action.run(this.context))),
          ),
      ],
    );

    return PageList(
      key: PageStorageKey(('episode', id)),
      inset: true,
      children: [
        Padding(
          padding: EdgeInsets.symmetric(horizontal: desktop ? 12 : 0),
          // The phone layout has no room for a large-text title beside the cover.
          child: CoverHeading(urls: covers, above: !desktop, child: heading),
        ),
        SizedBox(height: desktop ? 16 : 10),
        Padding(
          padding: EdgeInsets.symmetric(horizontal: desktop ? 12 : 0),
          child: desktop
              ? Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: IntrinsicWidth(child: buttons),
                )
              : buttons,
        ),
        if (_error case final String error) EinkError(error, inset: true),
        Padding(
          padding: EdgeInsets.fromLTRB(
            desktop ? 12 : 0,
            12,
            desktop ? 12 : 0,
            0,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              if (meta.isNotEmpty)
                Text(meta.join(metadataSeparator), style: detailStyle),
              FutureBuilder<String>(
                key: ObjectKey(description),
                future: description,
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        EinkError(strings.descriptionFailed),
                        TextButton(
                          onPressed: () => setState(() => _description = null),
                          child: Text(strings.retry, style: buttonLabelStyle),
                        ),
                      ],
                    );
                  }
                  final text = snapshot.data;
                  return text == null || text.isEmpty
                      ? const SizedBox.shrink()
                      : PlainLinks(text);
                },
              ),
            ],
          ),
        ),
      ],
    );
  }
}

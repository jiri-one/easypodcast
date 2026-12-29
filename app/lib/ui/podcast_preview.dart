import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import 'cover_image.dart';
import 'eink_widgets.dart';
import 'episode_text.dart';
import 'library_views.dart' show CoverThumbnail;
import 'plain_links.dart';
import 'theme.dart';

class PodcastPreviewPage extends StatefulWidget {
  const PodcastPreviewPage({
    super.key,
    required this.api,
    required this.result,
    required this.adding,
    required this.addError,
    required this.onAdd,
  });

  final ApiClient api;
  final DirectoryPodcast result;
  final bool adding;
  final String? addError;
  final VoidCallback onAdd;

  @override
  State<PodcastPreviewPage> createState() => _PodcastPreviewPageState();
}

class _PodcastPreviewPageState extends State<PodcastPreviewPage> {
  Future<PodcastPreview>? _preview;

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _preview ??= widget.api.previewPodcast(widget.result.feedUrl),
    builder: _body,
  );

  Widget _body(BuildContext context, AsyncSnapshot<PodcastPreview> snapshot) {
    final strings = context.strings;
    final result = widget.result;
    final cover = CoverImage.of(result.imageUrl, persist: false);
    return PageList(
      inset: true,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            if (cover != null) CoverThumbnail([cover]),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Semantics(
                    header: true,
                    child: Text(result.title, style: headingStyle),
                  ),
                  if (result.author.isNotEmpty)
                    Text(result.author, style: detailStyle),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        EinkButton(
          widget.adding ? strings.addingPodcast : strings.addPodcast,
          primary: true,
          minHeight: 52,
          onPressed: widget.onAdd,
          alternatives: [strings.addPodcast, strings.addingPodcast],
        ),
        if (widget.addError case final error?) ...[
          const SizedBox(height: 8),
          EinkError(error),
        ],
        const SizedBox(height: 16),
        if (snapshot.connectionState != ConnectionState.done)
          Text(strings.syncLoading, style: detailStyle)
        else if (snapshot.hasError) ...[
          EinkError(switch (snapshot.error) {
            ApiException(statusCode: 422) => strings.feedUnavailable,
            _ => strings.previewFailed,
          }),
          TextButton(
            onPressed: () => setState(() => _preview = null),
            child: Text(strings.retry, style: buttonLabelStyle),
          ),
        ] else if (snapshot.data case final preview?) ...[
          if (preview.description.isNotEmpty) ...[
            PlainLinks(preview.description, style: buttonLabelStyle),
            const SizedBox(height: 12),
          ],
          if (preview.link case final link? when link.isNotEmpty) ...[
            PlainLinks(link),
            const SizedBox(height: 12),
          ],
          if (preview.episodes.isEmpty)
            Text(strings.podcastEmpty, style: detailStyle)
          else
            Semantics(
              header: true,
              child: Text(
                strings.latestEpisodes(preview.episodeCount),
                style: detailStyle.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
          for (final episode in preview.episodes) _episode(context, episode),
        ],
      ],
    );
  }

  Widget _episode(BuildContext context, PreviewEpisode episode) {
    final strings = context.strings;
    final meta = [
      if (episode.publishedAt case final date?)
        DateFormat.yMd(strings.localeName).format(date.toLocal()),
      if (episode.durationS case final seconds? when seconds > 0)
        minuteLength(strings, Duration(seconds: seconds)),
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(episode.title, style: rowTitleStyle),
          if (meta.isNotEmpty)
            Text(meta.join(metadataSeparator), style: metadataStyle),
        ],
      ),
    );
  }
}

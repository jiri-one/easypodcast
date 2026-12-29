import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../core/models.dart';

// A leaf call would block garbage collection while the network is slow.
@Native<Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>)>(
  symbol: 'easypodcast_call',
)
external Pointer<Utf8> _callNative(Pointer<Utf8> method, Pointer<Utf8> request);

@Native<Void Function(Pointer<Utf8>)>(symbol: 'easypodcast_free')
external void _free(Pointer<Utf8> reply);

@Native<Void Function()>(symbol: 'easypodcast_cancel')
external void _cancel();

enum FeedErrorKind { connection, feed, internal }

final class FeedLibraryException implements Exception {
  const FeedLibraryException(this.kind, this.message);

  final FeedErrorKind kind;
  final String message;

  @override
  String toString() => message;
}

typedef FeedResponse = ({
  String url,
  String etag,
  String lastModified,
  String bodyHash,
  FeedDocument? document,
});

typedef FeedDocument = ({
  String title,
  String author,
  String description,
  String? imageUrl,
  String? link,
  List<FeedEpisode> episodes,
});

typedef FeedEpisode = ({
  String guid,
  String title,
  int? publishedAt,
  int? durationS,
  String enclosureUrl,
  String? enclosureType,
  int? enclosureLength,
  String? link,
  String? imageUrl,
  String description,
  String searchTitle,
  String searchDescription,
  String fingerprint,
});

typedef StoredEpisode = ({int id, String guid, String enclosureUrl});
typedef IncomingEpisode = ({
  String guid,
  String enclosureUrl,
  int? publishedAt,
});
typedef EpisodeMatch = ({
  int index,
  int? id,
  String guid,
  int? estimatedPublication,
});
typedef FeedMatches = ({List<EpisodeMatch> episodes, List<String> ambiguous});
typedef FeedDirectoryPodcast = ({
  String feedUrl,
  String title,
  String author,
  String? imageUrl,
});
typedef OpmlPodcast = ({String title, String feedUrl, String? link});

typedef _Json = Map<String, Object?>;

_Json _call(String method, _Json request) {
  final reply = using(
    (arena) => _callNative(
      method.toNativeUtf8(allocator: arena),
      jsonEncode(request).toNativeUtf8(allocator: arena),
    ),
  );
  try {
    final bytes = reply.cast<Uint8>().asTypedList(reply.length);
    final data = utf8.decoder.fuse(json.decoder).convert(bytes) as _Json;
    if (data['error'] case final _Json error) {
      throw FeedLibraryException(
        FeedErrorKind.values.byName(error['kind'] as String),
        error['message'] as String,
      );
    }
    return data['result'] as _Json;
  } finally {
    _free(reply);
  }
}

FeedDocument _document(_Json data) => (
  title: data['title'] as String,
  author: data['author'] as String,
  description: data['description'] as String,
  imageUrl: data['image_url'] as String?,
  link: data['link'] as String?,
  episodes: List<FeedEpisode>.unmodifiable(
    (data['episodes'] as List).cast<_Json>().map(
      (e) => (
        guid: e['guid'] as String,
        title: e['title'] as String,
        publishedAt: e['published_at'] as int?,
        durationS: e['duration_s'] as int?,
        enclosureUrl: e['enclosure_url'] as String,
        enclosureType: e['enclosure_type'] as String?,
        enclosureLength: e['enclosure_length'] as int?,
        link: e['link'] as String?,
        imageUrl: e['image_url'] as String?,
        description: e['description'] as String,
        searchTitle: e['search_title'] as String,
        searchDescription: e['search_description'] as String,
        fingerprint: e['fingerprint'] as String,
      ),
    ),
  ),
);

final class FeedLibrary {
  const FeedLibrary();

  Future<String> normalizeUrl(String url) =>
      Isolate.run(() => _call('normalize_url', {'url': url})['url'] as String);

  Future<FeedResponse> fetch(
    String url, {
    String? etag,
    String? lastModified,
    String bodyHash = '',
  }) => Isolate.run(() {
    final data = _call('fetch', {
      'url': url,
      'etag': etag,
      'last_modified': lastModified,
      'body_hash': bodyHash,
    });
    final document = data['document'] as _Json?;
    return (
      url: data['url'] as String,
      etag: data['etag'] as String,
      lastModified: data['last_modified'] as String,
      bodyHash: data['body_hash'] as String,
      document: document == null ? null : _document(document),
    );
  });

  Future<PodcastPreview> preview(String url) => Isolate.run(
    () => PodcastPreview.fromJson(_call('preview', {'url': url})),
  );

  Future<FeedMatches> match({
    required List<StoredEpisode> existing,
    required List<String> ambiguous,
    required List<IncomingEpisode> incoming,
  }) => Isolate.run(() {
    final data = _call('match', {
      'existing': [
        for (final e in existing)
          {'id': e.id, 'guid': e.guid, 'enclosure_url': e.enclosureUrl},
      ],
      'ambiguous': ambiguous,
      'incoming': [
        for (final e in incoming)
          {
            'guid': e.guid,
            'enclosure_url': e.enclosureUrl,
            'published_at': e.publishedAt,
          },
      ],
    });
    return (
      episodes: List<EpisodeMatch>.unmodifiable(
        (data['episodes'] as List).cast<_Json>().map(
          (e) => (
            index: e['index'] as int,
            id: e['id'] as int?,
            guid: e['guid'] as String,
            estimatedPublication: e['estimated_publication'] as int?,
          ),
        ),
      ),
      ambiguous: List<String>.unmodifiable(data['ambiguous'] as List),
    );
  });

  Future<List<String>> normalizeTexts(List<String> texts) => Isolate.run(
    () => List<String>.unmodifiable(
      _call('normalize_texts', {'texts': texts})['texts'] as List,
    ),
  );

  Future<List<FeedDirectoryPodcast>> searchDirectory(
    String query, {
    required String appleUrl,
    String? youradioUrl,
  }) => Isolate.run(() {
    final data = _call('search_directory', {
      'query': query,
      'apple_url': appleUrl,
      'youradio_url': youradioUrl,
    });
    return List<FeedDirectoryPodcast>.unmodifiable(
      (data['podcasts'] as List).cast<_Json>().map(
        (p) => (
          feedUrl: p['feed_url'] as String,
          title: p['title'] as String,
          author: p['author'] as String,
          imageUrl: p['image_url'] as String?,
        ),
      ),
    );
  });

  Future<List<String>> parseOpml(String opml) => Isolate.run(
    () => List<String>.unmodifiable(
      _call('parse_opml', {'opml': opml})['urls'] as List,
    ),
  );

  Future<String> exportOpml(List<OpmlPodcast> podcasts) => Isolate.run(
    () =>
        _call('export_opml', {
              'podcasts': [
                for (final p in podcasts)
                  {'title': p.title, 'feed_url': p.feedUrl, 'link': p.link},
              ],
            })['opml']
            as String,
  );

  Future<Uint8List> thumbnail(String url) => Isolate.run(
    () => base64Decode(_call('thumbnail', {'url': url})['jpeg'] as String),
  );

  void cancel() => _cancel();
}

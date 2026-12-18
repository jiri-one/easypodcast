import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../core/api.dart';
import '../core/models.dart';

const coverGrayscale = ui.ColorFilter.matrix([
  0.2126,
  0.7152,
  0.0722,
  0,
  0,
  0.2126,
  0.7152,
  0.0722,
  0,
  0,
  0.2126,
  0.7152,
  0.0722,
  0,
  0,
  0,
  0,
  0,
  1,
  0,
]);

String? validCoverUrl(String? url) {
  final trimmed = url?.trim();
  if (trimmed == null) return null;
  final uri = Uri.tryParse(trimmed);
  return uri != null &&
          uri.host.isNotEmpty &&
          (uri.scheme == 'https' || uri.scheme == 'http')
      ? trimmed
      : null;
}

/// The episode's own cover first, then the podcast's.
List<String> coverUrls(Episode? episode, Podcast? podcast) => {
  ?validCoverUrl(episode?.imageUrl),
  ?validCoverUrl(podcast?.imageUrl),
}.toList();

String? ownCoverUrl(Episode episode, Podcast? podcast) {
  final own = episode.imageUrl?.trim();
  if (own == null || own == podcast?.imageUrl?.trim()) return null;
  return validCoverUrl(own);
}

class CoverImage extends ImageProvider<CoverImage> {
  const CoverImage(this.url, {this.persist = true, this.scale = 1});

  static CoverImage? of(String? url, {bool persist = true}) =>
      switch (validCoverUrl(url)) {
        final String valid => CoverImage(valid, persist: persist),
        null => null,
      };

  static const _maxCacheBytes = 64 * 1024 * 1024;
  // Room an eviction leaves, so the saves after it need not list the folder.
  static const _evictionRoom = 4 * 1024 * 1024;
  static final _downloads = <String, Future<Uint8List>>{};
  static Future<void> _cacheWrites = Future.value();
  // Listing thousands of thumbnails is slow on a phone, so a save adds to the
  // size the last listing of its folder found.
  static ({String folder, int bytes})? _listed;

  final String url;
  // Directory thumbnails stay out of the disk cache kept for subscribed podcasts.
  final bool persist;
  final double scale;

  static Future<File?> prefetch(String url) async {
    final cover = CoverImage(url);
    try {
      final file = await cover._cacheFile();
      if (file == null) return null;
      if (await file.exists()) {
        await _touch(file);
        return file;
      }
      await cover._cache(file, await cover._sharedDownload());
      return await file.exists() ? file : null;
    } on Object {
      // Artwork is optional.
      return null;
    }
  }

  static Future<Uri?> artwork(Episode episode, Podcast? podcast) async =>
      (await _firstImage(coverUrls(episode, podcast), prefetch))?.uri;

  // Browsing in the car never downloads, but it counts as a use, so eviction
  // keeps the covers the car shows.
  static Future<Uri?> listArtwork(Episode? episode, Podcast? podcast) async {
    final file = await _firstImage(
      coverUrls(episode, podcast),
      (url) => CoverImage(url)._cacheFile(),
    );
    if (file == null) return null;
    await _touch(file);
    return Uri.parse(
      'content://one.jiri.easypodcast.covers/${path.basename(file.path)}',
    );
  }

  static Future<File?> _firstImage(
    List<String> urls,
    Future<File?> Function(String url) find,
  ) async {
    for (final url in urls) {
      final file = await find(url);
      if (file != null && await _isImage(file)) return file;
    }
    return null;
  }

  // The cache keeps any status 200 body, and Android shows no cover for one
  // that is not an image.
  static Future<bool> _isImage(File file) async {
    try {
      final head = latin1.decode(
        await file.openRead(0, 12).expand((bytes) => bytes).toList(),
      );
      return head.startsWith('\xff\xd8\xff') ||
          head.startsWith('\x89PNG') ||
          head.startsWith('GIF8') ||
          (head.startsWith('RIFF') && head.endsWith('WEBP'));
    } on FileSystemException {
      return false;
    }
  }

  ResizeImage resized(double side, double devicePixelRatio) =>
      _ResizedCover(this, math.max(1, (side * devicePixelRatio).round()));

  ResizeImage enlarged(Size room, double devicePixelRatio) => _EnlargedCover(
    this,
    width: math.max(1, (room.width * devicePixelRatio).round()),
    height: math.max(1, (room.height * devicePixelRatio).round()),
  );

  @override
  Future<CoverImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(CoverImage key, ImageDecoderCallback decode) =>
      OneFrameImageStreamCompleter(key._load(decode));

  Future<ImageInfo> _load(ImageDecoderCallback decode) async {
    final file = persist ? await _cacheFile() : null;
    if (file != null) {
      try {
        final image = await _decode(await file.readAsBytes(), decode);
        unawaited(_touch(file));
        return image;
      } on Exception {
        // The cache can be cleared while an image is loading.
      }
    }
    final bytes = await _sharedDownload();
    final image = await _decode(bytes, decode);
    await _cache(file, bytes);
    return image;
  }

  // Eviction drops the oldest files first, so use counts as a write.
  static Future<void> _touch(File file) async {
    try {
      await file.setLastModified(DateTime.now());
    } on FileSystemException {
      // The cache can be cleared at any time.
    }
  }

  // A prefetch and a display that overlap share one request.
  Future<Uint8List> _sharedDownload() => _downloads.putIfAbsent(
    url,
    () => _download().whenComplete(() {
      _downloads.remove(url);
    }),
  );

  Future<void> _cache(File? file, Uint8List bytes) async {
    if (file != null && bytes.length <= _maxCacheBytes) {
      await (_cacheWrites = _cacheWrites.then((_) => _save(file, bytes)));
    }
  }

  Future<ImageInfo> _decode(
    Uint8List bytes,
    ImageDecoderCallback decode,
  ) async {
    final codec = await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
    try {
      return ImageInfo(image: (await codec.getNextFrame()).image, scale: scale);
    } finally {
      codec.dispose();
    }
  }

  Future<File?> _cacheFile() async {
    try {
      final root = await getApplicationCacheDirectory();
      final hash = utf8
          .encode(url)
          .fold<int>(
            0xcbf29ce484222325,
            (hash, byte) => (hash ^ byte) * 0x100000001b3,
          );
      return File(
        path.join(root.path, 'podcast-covers', '${hash.toRadixString(16)}.img'),
      );
    } on Exception {
      return null;
    }
  }

  Future<Uint8List> _download() async {
    final client = http.Client();
    try {
      return await _read(client).timeout(const Duration(seconds: 10));
    } finally {
      client.close();
    }
  }

  // An error page or a huge image would otherwise be read whole; the limit is
  // the server's for thumbnails.
  Future<Uint8List> _read(http.Client client) async {
    const limit = 16 << 20;
    final response = await client.send(http.Request('GET', Uri.parse(url)));
    if (response.statusCode != HttpStatus.ok ||
        (response.contentLength ?? 0) > limit) {
      throw const FormatException('Cover image unavailable');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      bytes.add(chunk);
      if (bytes.length > limit) {
        throw const FormatException('Cover image unavailable');
      }
    }
    return bytes.takeBytes();
  }

  Future<void> _save(File file, Uint8List bytes) async {
    final directory = file.parent;
    final pending = File(path.join(directory.path, 'cover.tmp'));
    try {
      await directory.create(recursive: true);
      await pending.writeAsBytes(bytes);
      await pending.rename(file.path);
      final listed = _listed;
      if (listed != null &&
          listed.folder == directory.path &&
          listed.bytes + bytes.length <= _maxCacheBytes) {
        _listed = (folder: listed.folder, bytes: listed.bytes + bytes.length);
        return;
      }
      final cached = <(File, FileStat)>[];
      var total = 0;
      await for (final entry in directory.list(followLinks: false)) {
        if (entry is! File || path.extension(entry.path) != '.img') continue;
        final stat = await entry.stat();
        if (stat.type != FileSystemEntityType.file) continue;
        total += stat.size;
        if (entry.path != file.path) cached.add((entry, stat));
      }
      if (total > _maxCacheBytes) {
        cached.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
        for (final (entry, stat) in cached) {
          await entry.delete();
          total -= stat.size;
          if (total <= _maxCacheBytes - _evictionRoom) break;
        }
      }
      _listed = (folder: directory.path, bytes: total);
    } on FileSystemException {
      _listed = null;
      try {
        await pending.delete();
      } on FileSystemException {
        return;
      }
    }
  }

  @override
  bool operator ==(Object other) =>
      other is CoverImage && other.url == url && other.scale == scale;

  @override
  int get hashCode => Object.hash(url, scale);
}

class EpisodeThumbnail extends CoverImage {
  // Episodes that share an image share its thumbnail.
  EpisodeThumbnail(this.api, this.episodeId, this.imageUrl)
    : super('thumbnail:$imageUrl');

  final ApiClient api;
  final int episodeId;
  final String imageUrl;

  @override
  Future<Uint8List> _download() => api.episodeThumbnail(episodeId, imageUrl);
}

class _ResizedCover extends ResizeImage {
  const _ResizedCover(super.imageProvider, int pixels)
    : super(width: pixels, height: pixels, policy: ResizeImagePolicy.fit);

  // A list that jumps or restores its offset builds and drops the rows on the
  // way; a key that resolves after that lets Image skip their downloads.
  @override
  Future<ResizeImageKey> obtainKey(ImageConfiguration configuration) => super
      .obtainKey(configuration)
      .then(
        (key) => PaintingBinding.instance.imageCache.containsKey(key)
            ? key
            : Future.value(key),
      );
}

// A window-sized decode is too big to keep in the image cache once nothing
// shows it, including one that finishes after its view has closed.
class _EnlargedCover extends ResizeImage {
  const _EnlargedCover(super.imageProvider, {super.width, super.height})
    : super(policy: ResizeImagePolicy.fit);

  @override
  void resolveStreamForKey(
    ImageConfiguration configuration,
    ImageStream stream,
    ResizeImageKey key,
    ImageErrorListener handleError,
  ) {
    super.resolveStreamForKey(configuration, stream, key, handleError);
    stream.completer?.addOnLastListenerRemovedCallback(() {
      final cache = PaintingBinding.instance.imageCache;
      // clear() drops pending images in a loop that an eviction would break.
      if (cache.statusForKey(key).keepAlive) {
        cache.evict(key, includeLive: false);
      }
    });
  }
}

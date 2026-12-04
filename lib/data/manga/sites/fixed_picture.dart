// Pages a site serves cut up: GigaViewer's 4×4 tiles transposed ("baku"), Comici's 4×4 tiles in a
// shuffled order (the downloader's gigaviewer.go and comici.go). The picture is fetched as
// usual and drawn back in order before it is shown.

import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// How a page's tiles are put back.
sealed class PictureFix {
  const PictureFix();

  /// Each tile's place in the scrambled picture and its place in the page, for a picture
  /// [w] × [h].
  List<(ui.Rect from, ui.Rect to)> tiles(int w, int h);
}

/// GigaViewer: a 4×4 grid of tiles floor(size / 32) × 8 pixels, transposed; the strips past
/// the grid stay where they are.
class GigaTiles extends PictureFix {
  const GigaTiles();

  @override
  List<(ui.Rect, ui.Rect)> tiles(int w, int h) {
    final cw = (w ~/ 32 * 8).toDouble(), ch = (h ~/ 32 * 8).toDouble();
    return [
      for (var row = 0; row < 4; row++)
        for (var col = 0; col < 4; col++) (ui.Rect.fromLTWH(col * cw, row * ch, cw, ch), ui.Rect.fromLTWH(row * cw, col * ch, cw, ch)),
    ];
  }
}

/// Comici: tile i of the 4×4 grid, numbered down each column, comes from tile [order][i].
class ComiciTiles extends PictureFix {
  const ComiciTiles(this.order);
  final List<int> order;

  @override
  List<(ui.Rect, ui.Rect)> tiles(int w, int h) {
    final tw = (w ~/ 4).toDouble(), th = (h ~/ 4).toDouble();
    return [
      for (final (i, from) in order.indexed) (ui.Rect.fromLTWH(from ~/ 4 * tw, from % 4 * th, tw, th), ui.Rect.fromLTWH(i ~/ 4 * tw, i % 4 * th, tw, th)),
    ];
  }
}

/// Pictures to fix, and pictures that want headers of their own (MangaPlus's, each with its own
/// viewer token), by their address: noted by the sites as they give a chapter's pages.
abstract final class SitePictures {
  static final _fixes = <String, PictureFix>{};
  static final _headers = <String, Map<String, String>>{};

  static void note(String url, {PictureFix? fix, Map<String, String>? headers}) {
    if (fix != null) {
      _fixes[url] = fix;
      if (_fixes.length > 3000) _fixes.remove(_fixes.keys.first);
    }
    if (headers != null) {
      _headers[url] = headers;
      if (_headers.length > 3000) _headers.remove(_headers.keys.first);
    }
  }

  static PictureFix? fixFor(String url) => _fixes[url];
  static Map<String, String>? headersFor(String url) => _headers[url];
}

/// A page picture put back in order by [fix].
@immutable
class FixedPicture extends ImageProvider<FixedPicture> {
  const FixedPicture(this.url, this.fix, {this.headers});
  final String url;
  final PictureFix fix;
  final Map<String, String>? headers;

  @override
  Future<FixedPicture> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(FixedPicture key, ImageDecoderCallback decode) => OneFrameImageStreamCompleter(_load(decode));

  Future<ImageInfo> _load(ImageDecoderCallback decode) async {
    final file = await DefaultCacheManager().getSingleFile(url, headers: headers ?? const {});
    return ImageInfo(image: await untangle(await file.readAsBytes(), fix));
  }

  @override
  bool operator ==(Object other) => other is FixedPicture && other.url == url;

  @override
  int get hashCode => url.hashCode;
}

/// [bytes] (a picture file) drawn back in order by [fix].
Future<ui.Image> untangle(Uint8List bytes, PictureFix fix) async {
  // (decoded at its own size: the tiles' edges are whole pixels of the file)
  final codec = await ui.instantiateImageCodec(bytes);
  final src = (await codec.getNextFrame()).image;
  final w = src.width, h = src.height;
  final rec = ui.PictureRecorder();
  final canvas = ui.Canvas(rec);
  final paint = ui.Paint()..filterQuality = ui.FilterQuality.none;
  canvas.drawImage(src, ui.Offset.zero, paint);
  for (final (from, to) in fix.tiles(w, h)) {
    canvas.drawImageRect(src, from, to, paint);
  }
  final out = await rec.endRecording().toImage(w, h);
  src.dispose();
  return out;
}

/// The same, as a PNG file's bytes (a downloaded page is kept the way it reads).
Future<Uint8List> untangledPng(Uint8List bytes, PictureFix fix) async {
  final image = await untangle(bytes, fix);
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return png!.buffer.asUint8List();
}

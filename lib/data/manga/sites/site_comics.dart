// The built-in manga sites (site_list.dart) for the Manga page and the reader: a site's lists,
// its search, a series' details and chapters (kept for the run), a chapter's pages, with each
// picture's Referer noted for when it is drawn.

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../models/manga/manga.dart';
import '../../../models/manga/manga_chapter.dart';
import 'manga_site.dart';
import 'site_list.dart';

abstract final class SiteComics {
  static List<Manga> _noted(MangaSite s, List<Manga> l) {
    for (final m in l) {
      MangaSites.notePicture(m.coverNormal ?? '', s);
    }
    return l;
  }

  // (sliders built as you scroll, and a search of every site, ask a few sites at a time)
  static const _width = 10;
  static int _running = 0;
  static final _queue = <Completer<void>>[];

  static Future<T> _inTurn<T>(Future<T> Function() job) async {
    if (_running >= _width) {
      final c = Completer<void>();
      _queue.add(c);
      await c.future;
    }
    _running++;
    try {
      return await job();
    } finally {
      _running--;
      if (_queue.isNotEmpty) _queue.removeAt(0).complete();
    }
  }

  /// A page of [list], one of [s]'s lists.
  static Future<List<Manga>> page(MangaSite s, String list, {int page = 1}) => _inTurn(() async => _noted(s, await s.list(list, page)));

  /// A page of what [s]'s search finds for [query].
  static Future<List<Manga>> search(MangaSite s, String query, {int page = 1}) => _inTurn(() async => _noted(s, await s.search(query, page)));

  static final _seriesCache = <String, Future<({Manga manga, List<MangaChapter> chapters})>>{};

  /// [m]'s details and chapters, from its site. Kept for the run; one that failed is asked again.
  static Future<({Manga manga, List<MangaChapter> chapters})> series(Manga m) {
    final f = _seriesCache[m.id] ??= _load(m);
    f.then((_) {}, onError: (Object _) {
      if (_seriesCache[m.id] == f) _seriesCache.remove(m.id);
    });
    return f;
  }

  static Future<({Manga manga, List<MangaChapter> chapters})> _load(Manga m) async {
    final at = MangaSites.resolve(m.id);
    if (at == null) throw StateError("VyseTV doesn't have this series' site any more");
    // (a series saved before its site changed address keeps its own link)
    final x = await at.site.series(m);
    MangaSites.notePicture(x.manga.coverNormal ?? '', at.site);
    MangaSites.notePicture(m.coverNormal ?? '', at.site);
    return x;
  }

  /// Chapter [c]'s pages, in order.
  static Future<List<String>> pages(MangaChapter c) async {
    final at = MangaSites.resolve(c.id);
    if (at == null || !at.own.startsWith('ch:')) throw StateError("VyseTV doesn't have this chapter's site any more");
    final l = await at.site.pages(at.own.substring(3));
    for (final u in l) {
      MangaSites.notePicture(u, at.site);
    }
    return l;
  }

  @visibleForTesting
  static void debugReset() => _seriesCache.clear();
}

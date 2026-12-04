// Manga in Downloads: a series' chapters queued for download, one download each (a folder of
// its pages, see downloads.dart), and the series and chapters made again from what was saved, so
// the reader opens them with or without the internet.

import '../../models/manga/manga.dart';
import '../../models/manga/manga_chapter.dart';
import '../downloads/downloads.dart';
import 'manga_library.dart' show ChapterLabel, MangaArt, readingOrder;

/// Queues [chapters] of [m] (oldest first, so they come in reading order). Gives how many were
/// new to Downloads; ones already there or on their way are left as they are.
Future<int> downloadChapters(Manga m, List<MangaChapter> chapters) => Downloads.instance.addAll([
      for (final c in chapters)
        DownloadRequest(
          title: m.title,
          kind: DownloadKind.manga,
          url: c.id,
          detail: [c.label, ?c.subtitle].join(' · '),
          poster: m.cover,
          meta: {
            'series': {'id': m.id, 'title': m.title, 'url': m.url, 'cover': ?m.cover, 'type': ?m.type},
            'chapter': {'id': c.id, 'name': c.rawName, 'url': c.url, 'number': ?c.number, 'title': ?c.name},
          },
        ),
    ]);

/// The manga chapters in Downloads, by series id, each series' in reading order.
Map<String, List<DownloadItem>> savedSeries() {
  final out = <String, List<DownloadItem>>{};
  for (final d in Downloads.instance.items) {
    if (d.kind != DownloadKind.manga) continue;
    final s = d.meta['series'];
    out.putIfAbsent(s is Map ? '${s['id']}' : d.title, () => []).add(d);
  }
  for (final e in out.entries) {
    final chapters = [for (final d in e.value) chapterOf(d)];
    final order = readingOrder(chapters);
    e.value.sort((a, b) => order.indexWhere((c) => c.id == a.url).compareTo(order.indexWhere((c) => c.id == b.url)));
  }
  return out;
}

/// The series a saved chapter belongs to.
Manga seriesOf(DownloadItem d) {
  final s = d.meta['series'] is Map ? d.meta['series'] as Map : const {};
  final cover = s['cover'] as String? ?? d.poster;
  return Manga(
    id: '${s['id'] ?? d.url}',
    title: '${s['title'] ?? d.title}',
    url: '${s['url'] ?? ''}',
    coverNormal: cover,
    coverSmall: cover,
    type: s['type'] as String?,
  );
}

/// The chapter a download is.
MangaChapter chapterOf(DownloadItem d) {
  final c = d.meta['chapter'] is Map ? d.meta['chapter'] as Map : const {};
  return MangaChapter(
    id: d.url,
    rawName: '${c['name'] ?? d.detail}',
    url: '${c['url'] ?? ''}',
    number: (c['number'] as num?)?.toDouble(),
    name: c['title'] as String?,
  );
}

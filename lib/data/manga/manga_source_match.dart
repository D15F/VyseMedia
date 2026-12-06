// Connects imported Mihon / Tachiyomi entries (`mihon:...`) — or any series whose source you want
// to switch — to VyseTV's built-in manga sources (WeebCentral, MangaSites, and comic plugins).
//
// Once matched or picked by hand, the linked source series travels with `MangaFavorites` so every
// device signed into your Vyse account opens the same source without searching again.

import 'package:flutter/foundation.dart';
import 'package:string_similarity/string_similarity.dart';

import '../../models/manga/manga.dart';
import '../../models/manga/manga_chapter.dart';
import 'aidoku/aidoku_sources.dart';
import 'manga_library.dart';
import 'plugin_comics.dart';
import 'sites/manga_site.dart';
import 'sites/site_comics.dart';
import 'sites/site_list.dart';

@immutable
class MangaSourceCandidate {
  const MangaSourceCandidate({
    required this.sourceKey,
    required this.sourceName,
    required this.manga,
    required this.score,
  });

  final String sourceKey;
  final String sourceName;
  final Manga manga;
  final double score;
}

abstract final class MangaSourceMatch {
  static bool isImported(String id) => id.startsWith('mihon:');

  static final _inFlight = <String, Future<Manga?>>{};

  /// Test hooks so unit and widget tests can exercise source matching offline.
  @visibleForTesting
  static Future<List<MangaSourceCandidate>> Function(String query)? debugSearch;

  @visibleForTesting
  static Future<List<MangaChapter>> Function(Manga sourceManga)? debugRawChapters;

  /// Human-readable source label for [m] (taking any linked override into account).
  static String sourceLabelOf(Manga m) {
    final target = MangaFavorites.linkedOf(m.id) ?? m;
    return directSourceLabel(target);
  }

  /// Human-readable source label for a concrete source [Manga] without dereferencing links.
  static String directSourceLabel(Manga target) {
    if (isImported(target.id)) return 'Unmatched';
    if (AidokuSources.isAidoku(target.id)) {
      return target.type?.isNotEmpty == true ? target.type! : AidokuSources.sourceNameOf(target.id);
    }
    if (PluginComics.isPlugin(target.id)) return target.type?.isNotEmpty == true ? target.type! : 'Plugin';
    if (MangaSites.isSite(target.id)) return MangaSites.resolve(target.id)?.site.name ?? 'Manga Site';
    return 'WeebCentral';
  }

  /// Active source [Manga] for [m]: its saved linked source if any, else auto-matched when [m] is
  /// an imported `mihon:...` series, else [m] itself.
  static Future<Manga?> resolveSource(Manga m) async {
    await MangaFavorites.load();
    final saved = MangaFavorites.linkedOf(m.id);
    if (saved != null && !isImported(saved.id)) return saved;
    if (!isImported(m.id)) return m;

    final existing = _inFlight[m.id];
    if (existing != null) return existing;

    final job = _autoMatch(m);
    _inFlight[m.id] = job;
    try {
      return await job;
    } finally {
      if (_inFlight[m.id] == job) _inFlight.remove(m.id);
    }
  }

  /// Resolves chapters for [m], automatically matching across VyseTV's sources when [m] was
  /// imported from a Mihon backup (or using the user's chosen source override when set).
  static Future<List<MangaChapter>> chaptersFor(Manga m) async {
    await MangaFavorites.load();
    final saved = MangaFavorites.linkedOf(m.id);
    if (saved != null && !isImported(saved.id)) {
      return rawChaptersOf(saved);
    }
    if (!isImported(m.id)) {
      return rawChaptersOf(m);
    }

    // Auto-match and verify the chosen candidate actually has readable chapters.
    final candidates = await searchCandidates(m.title, targetAuthor: m.author, fastOnly: true);
    for (final c in candidates.take(5)) {
      if (c.score < 0.58) break;
      try {
        final chaps = await rawChaptersOf(c.manga).timeout(const Duration(seconds: 18));
        if (chaps.isNotEmpty) {
          await linkSource(m, c.manga);
          return chaps;
        }
      } catch (_) {}
    }
    return const <MangaChapter>[];
  }

  static Future<Manga?> _autoMatch(Manga m) async {
    final candidates = await searchCandidates(m.title, targetAuthor: m.author, fastOnly: true);
    for (final c in candidates.take(5)) {
      if (c.score < 0.58) break;
      try {
        final chaps = await rawChaptersOf(c.manga).timeout(const Duration(seconds: 18));
        if (chaps.isNotEmpty) {
          await linkSource(m, c.manga);
          return c.manga;
        }
      } catch (_) {}
    }
    return null;
  }

  /// Links [libraryManga] to [sourceManga] (and fills in any missing cover / author / synopsis on
  /// [libraryManga]), persisting locally and syncing via `AccountSync`.
  static Future<void> linkSource(Manga libraryManga, Manga sourceManga) async {
    await MangaFavorites.setLinked(libraryManga, sourceManga);
    // Enrich missing cover or metadata on the saved library entry if needed.
    if (MangaFavorites.has(libraryManga) && (libraryManga.cover == null || (libraryManga.synopsis?.isEmpty ?? true))) {
      final meta = MangaFavorites.metaOf(libraryManga.id);
      await MangaFavorites.put(
        Manga(
          id: libraryManga.id,
          title: libraryManga.title,
          coverSmall: libraryManga.coverSmall ?? sourceManga.coverSmall ?? sourceManga.coverNormal,
          coverNormal: libraryManga.coverNormal ?? sourceManga.coverNormal ?? sourceManga.coverSmall,
          type: (libraryManga.type?.isNotEmpty ?? false) ? libraryManga.type : sourceManga.type,
          status: (libraryManga.status?.isNotEmpty ?? false) ? libraryManga.status : sourceManga.status,
          year: (libraryManga.year?.isNotEmpty ?? false) ? libraryManga.year : sourceManga.year,
          author: (libraryManga.author?.isNotEmpty ?? false) ? libraryManga.author : sourceManga.author,
          tags: libraryManga.tags.isNotEmpty ? libraryManga.tags : sourceManga.tags,
          synopsis: (libraryManga.synopsis?.isNotEmpty ?? false) ? libraryManga.synopsis : sourceManga.synopsis,
          url: libraryManga.url,
        ),
        folders: meta.folders,
        folderNames: meta.folderNames,
        linked: sourceManga,
        addedAt: meta.addedAt,
      );
    }
  }

  /// Fetches chapters directly from [sourceManga]'s underlying engine without link indirection.
  static Future<List<MangaChapter>> rawChaptersOf(Manga sourceManga) {
    if (debugRawChapters != null) return debugRawChapters!(sourceManga);
    return AidokuSources.isAidoku(sourceManga.id)
        ? AidokuSources.series(sourceManga).then((x) => x.chapters)
        : PluginComics.isPlugin(sourceManga.id)
        ? PluginComics.series(sourceManga).then((x) => x.chapters)
        : MangaSites.isSite(sourceManga.id)
        ? SiteComics.series(sourceManga).then((x) => x.chapters)
        : mangaService.getChapters(sourceManga.id);
  }

  /// Searches VyseTV's sources for [query] and returns ranked [MangaSourceCandidate]s.
  ///
  /// When [fastOnly] is true (auto-matching on open), asks WeebCentral, your pinned sites, comic
  /// plugins, and the top English sites concurrently. When false (the interactive "Switch source"
  /// dialog), searches a broader set of searchable sites and streams results via [onProgress].
  static Future<List<MangaSourceCandidate>> searchCandidates(
    String query, {
    String? targetAuthor,
    bool fastOnly = false,
    void Function(List<MangaSourceCandidate> current)? onProgress,
  }) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    if (debugSearch != null) {
      final res = await debugSearch!(q);
      onProgress?.call(res);
      return res;
    }

    await MangaSites.load();
    final adult = MangaSites.adult.value;
    final pinned = MangaSites.pinned.value;

    final tasks = <({String key, String name, double bonus, Future<List<Manga>> Function() run})>[
      (
        key: 'builtin',
        name: 'WeebCentral',
        bonus: 0.04,
        run: () => mangaService.searchManga(q, page: 1, allowAdult: adult),
      ),
    ];

    try {
      await AidokuSources.load();
      for (final a in AidokuSources.installed.value) {
        if (!adult && a.contentRating >= 2) continue;
        tasks.add((
          key: 'aidoku/${a.id}',
          name: a.name,
          bonus: 0.045,
          run: () => AidokuSources.search(a, q, page: 1),
        ));
      }
    } catch (_) {}

    try {
      final plugins = await PluginComics.sources();
      for (final p in plugins) {
        if (p.search != null) {
          tasks.add((
            key: 'plugin/${p.key}',
            name: p.name,
            bonus: 0.03,
            run: () => PluginComics.page(p, p.search!, page: 1, search: q),
          ));
        }
      }
    } catch (_) {}

    // Order sites: pinned first, then English searchable sites, then other languages.
    final searchableSites = [
      for (final s in MangaSites.all)
        if (s.searchable && (adult || !s.nsfw)) s,
    ];
    int siteRank(MangaSite s) {
      final p = pinned.indexOf(s.id);
      if (p >= 0) return p;
      final en = s.lang.split('-').first == 'en';
      return en ? 100 : 1000;
    }
    searchableSites.sort((a, b) => siteRank(a) - siteRank(b));

    final selectedSites = fastOnly ? searchableSites.take(8) : searchableSites.take(24);
    for (final s in selectedSites) {
      final isPinned = pinned.contains(s.id);
      tasks.add((
        key: 'site/${s.id}',
        name: s.name,
        bonus: isPinned ? 0.035 : 0.0,
        run: () => SiteComics.search(s, q, page: 1),
      ));
    }

    final normQuery = normalizeMangaTitle(q);
    final normAuthor = targetAuthor == null ? '' : normalizeMangaTitle(targetAuthor);
    final collected = <MangaSourceCandidate>[];
    final seenIds = <String>{};

    var nextIdx = 0;
    Future<void> worker() async {
      while (nextIdx < tasks.length) {
        final task = tasks[nextIdx++];
        var hits = const <Manga>[];
        try {
          hits = await task.run().timeout(Duration(seconds: fastOnly ? 10 : 15));
        } catch (_) {}
        if (hits.isEmpty) continue;

        var addedAny = false;
        for (final h in hits.take(fastOnly ? 5 : 8)) {
          if (!seenIds.add(h.id)) continue;
          final s = scoreMatch(
            candidateTitle: h.title,
            queryTitle: normQuery,
            candidateAuthor: h.author,
            targetAuthor: normAuthor,
            sourceBonus: task.bonus,
          );
          collected.add(MangaSourceCandidate(
            sourceKey: task.key,
            sourceName: task.name,
            manga: h,
            score: s,
          ));
          addedAny = true;
        }
        if (addedAny && onProgress != null) {
          collected.sort((a, b) => b.score.compareTo(a.score));
          onProgress(List.unmodifiable(collected));
        }
      }
    }

    final concurrency = fastOnly ? 6 : 8;
    await Future.wait([for (var w = 0; w < concurrency; w++) worker()]);
    collected.sort((a, b) => b.score.compareTo(a.score));
    return collected;
  }

  /// Scores how closely [candidateTitle] matches [queryTitle] (already normalised with
  /// [normalizeMangaTitle]).
  @visibleForTesting
  static double scoreMatch({
    required String candidateTitle,
    required String queryTitle,
    String? candidateAuthor,
    String targetAuthor = '',
    double sourceBonus = 0,
  }) {
    final normCand = normalizeMangaTitle(candidateTitle);
    if (normCand.isEmpty || queryTitle.isEmpty) return 0;

    double base;
    if (normCand == queryTitle) {
      base = 1.0;
    } else {
      final dice = StringSimilarity.compareTwoStrings(normCand, queryTitle);
      if (normCand.startsWith('$queryTitle ') || queryTitle.startsWith('$normCand ')) {
        final ratio = normCand.length < queryTitle.length
            ? normCand.length / queryTitle.length
            : queryTitle.length / normCand.length;
        base = (0.78 + 0.18 * ratio).clamp(dice, 0.96);
      } else {
        base = dice;
      }
    }

    if (targetAuthor.isNotEmpty && candidateAuthor != null && candidateAuthor.trim().isNotEmpty) {
      final normCandAuthor = normalizeMangaTitle(candidateAuthor);
      if (normCandAuthor.isNotEmpty &&
          (normCandAuthor.contains(targetAuthor) || targetAuthor.contains(normCandAuthor))) {
        base += 0.04;
      }
    }

    return base + sourceBonus;
  }

  @visibleForTesting
  static void debugReset() {
    _inFlight.clear();
    debugSearch = null;
    debugRawChapters = null;
  }
}

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/manga/manga.dart';
import '../../models/manga/manga_chapter.dart';
import '../../services/manga/manga_service.dart';

/// One scraper for the whole app.
final mangaService = MangaService();

extension MangaArt on Manga {
  String? get cover => coverNormal ?? coverSmall;
  String? get thumb => coverSmall ?? coverNormal;
}

extension ChapterLabel on MangaChapter {
  String get shortNumber {
    final n = number;
    if (n == null) return '';
    return n == n.roundToDouble() ? n.toInt().toString() : n.toString();
  }

  String get label => number == null ? (name ?? rawName) : 'Chapter $shortNumber';

  /// The chapter's own title, when it has one beyond the number.
  String? get subtitle {
    final t = name?.trim();
    if (t == null || t.isEmpty || t == label) return null;
    return t;
  }
}

final _volumeWord = RegExp(r'(?:^|[^a-z])(?:volume|vol|season)\.?\s*\d+(?:\.\d+)?', caseSensitive: false);
final _numberWord = RegExp(
    r'(?:^|[^a-z])(?:chapter|chap|ch|episode|ep|page|part|act|lesson|round|stage|step|phase|night|quest|issue|no)\.?\s*[#:\-]?\s*(\d+(?:\.\d+)?)|#\s*(\d+(?:\.\d+)?)',
    caseSensitive: false);
final _anyNumber = RegExp(r'\d+(?:\.\d+)?');
final _leadingNumber = RegExp(r'^\s*(\d+(?:\.\d+)?)');

/// [c]'s number: the source's own, else the one its name gives ("Page 197", "Episode 12",
/// "Vol. 2 Ch. 15.5", "# 40", "No. 431", "Mission 140.5", "12 - The Bridge"). Null when
/// neither has one ("Oneshot").
///
/// (The built-in source numbers only chapters called "Chapter". A third of its popular series
/// call theirs something else, Episode, #, No., Mission..., and with no numbers they were read
/// newest first: Next went back a chapter, and "Start reading" opened the latest.)
double? chapterNumber(MangaChapter c) {
  if (c.number != null) return c.number;
  for (final s in [c.rawName, ?c.name]) {
    final t = s.replaceAll(_volumeWord, ' ');
    final m = _numberWord.firstMatch(t);
    var n = m == null ? null : (m.group(1) ?? m.group(2));
    if (n == null) {
      // no word before it: the only number in the name, or the one it starts with
      final all = _anyNumber.allMatches(t).toList();
      n = all.length == 1 ? all.single.group(0) : _leadingNumber.firstMatch(t)?.group(1);
    }
    final v = n == null ? null : double.tryParse(n);
    if (v != null) return v;
  }
  return null;
}

/// Normalises a series title for cross-source and backup matching.
String normalizeMangaTitle(String s) => s
    .toLowerCase()
    .replaceAll(RegExp(r'[^\p{L}\p{N}\s]+', unicode: true), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// Oldest chapter first, which is the order the reader walks: "Next chapter" and turning past a
/// chapter's last page go on in the story, and turning back past its first page goes back.
///
/// Sources list a series newest first or oldest first (the built-in one, newest first); which,
/// its chapters' numbers say, their own or those in their names. The list is kept as the source
/// gave it, the right way round, as Mihon and Kotatsu keep a source's order: a chapter whose
/// name has another number or none ("Side Story 3", "Special") keeps its place among its
/// neighbours, and numbers that start again (Dragon Ball, then Dragon Ball Z) stay apart. Only
/// when the source numbers every chapter itself are they put in its numbers' order.
List<MangaChapter> readingOrder(List<MangaChapter> chapters) {
  var l = [...chapters];
  if (l.length < 2) return l;
  var nums = [for (final c in l) chapterNumber(c)];
  var up = 0, down = 0;
  double? last;
  for (final n in nums) {
    if (n == null) continue;
    if (last != null && n > last) up++;
    if (last != null && n < last) down++;
    last = n;
  }
  if (down > up) {
    l = l.reversed.toList();
    nums = nums.reversed.toList();
  }
  if (l.every((c) => c.number != null)) {
    // (two of one number, two groups' versions say, stay as they were listed)
    final at = [for (var i = 0; i < l.length; i++) i]
      ..sort((a, b) => l[a].number != l[b].number ? l[a].number!.compareTo(l[b].number!) : a - b);
    l = [for (final i in at) l[i]];
  }
  return l;
}

final _pictureNumbers = RegExp(r'\d+');

/// A chapter's pages in reading order. Sources give them in order (the built-in one's pictures
/// are named 0601-001.png, 0601-002.png...); but when every picture's file name numbers its page
/// at the same place, 1, 2, 3... with none missing, and the list is not in that order (backwards,
/// or sorted as text: 10.jpg before 2.jpg), it is put in it. Anything less certain is left as it
/// came.
List<String> pageOrder(List<String> pages) {
  if (pages.length < 2) return pages;
  List<int> numbersIn(String url) {
    final path = Uri.tryParse(url)?.path ?? url;
    var file = path.substring(path.lastIndexOf('/') + 1);
    final dot = file.lastIndexOf('.');
    if (dot > 0) file = file.substring(0, dot);
    return [for (final m in _pictureNumbers.allMatches(file)) int.tryParse(m.group(0)!) ?? -1];
  }

  final names = [for (final p in pages) numbersIn(p)];
  final k = names.first.length;
  if (k == 0 || names.any((n) => n.length != k || n.contains(-1))) return pages;
  // the last number in the name that counts the pages (the ones before it: the chapter's, say)
  for (var at = k - 1; at >= 0; at--) {
    final nums = [for (final n in names) n[at]];
    final sorted = [...nums]..sort();
    var counts = true;
    for (var i = 1; i < sorted.length && counts; i++) {
      counts = sorted[i] == sorted[0] + i;
    }
    if (!counts) continue;
    final inOrder = [for (var i = 0; i < pages.length; i++) i]..sort((a, b) => nums[a] - nums[b]);
    return [for (final i in inOrder) pages[i]];
  }
  return pages;
}

/// Extra library metadata carried alongside a saved [Manga] (folder assignments, linked VyseTV
/// source for imported entries, and timestamps for account sync).
class MangaEntryMeta {
  const MangaEntryMeta({
    this.folders = const [],
    this.folderNames = const [],
    this.linked,
    this.favorite = true,
    this.addedAt = 0,
    this.updatedAt = 0,
  });

  final List<String> folders;
  final List<String> folderNames;
  final Manga? linked;

  /// Whether this series is explicitly marked ♥ Favorite (shown on the Manga home Favorites shelf).
  /// Imported Mihon/Tachiyomi entries default to `false` (in Library & Folders, not auto-favorited).
  final bool favorite;
  final int addedAt;
  final int updatedAt;

  MangaEntryMeta copyWith({
    List<String>? folders,
    List<String>? folderNames,
    Manga? linked,
    bool clearLinked = false,
    bool? favorite,
    int? addedAt,
    int? updatedAt,
  }) =>
      MangaEntryMeta(
        folders: folders ?? this.folders,
        folderNames: folderNames ?? this.folderNames,
        linked: clearLinked ? null : (linked ?? this.linked),
        favorite: favorite ?? this.favorite,
        addedAt: addedAt ?? this.addedAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  static MangaEntryMeta fromJson(Map<String, dynamic> j) {
    Manga? linked;
    if (j['linked'] is Map) {
      try {
        final m = Manga.fromJson(Map<String, dynamic>.from(j['linked'] as Map));
        if (m.id.isNotEmpty) linked = m;
      } catch (_) {}
    }
    return MangaEntryMeta(
      folders: [for (final f in (j['folders'] as List?) ?? const []) if ('$f'.isNotEmpty) '$f'],
      folderNames: [for (final f in (j['folderNames'] as List?) ?? const []) if ('$f'.trim().isNotEmpty) '$f'.trim()],
      linked: linked,
      favorite: j['fav'] != false,
      addedAt: (j['addedAt'] as num?)?.toInt() ?? 0,
      updatedAt: (j['u'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> attachTo(Manga m) => {
        ...m.toJson(),
        if (!favorite) 'fav': false,
        if (folders.isNotEmpty) 'folders': folders,
        if (folderNames.isNotEmpty) 'folderNames': folderNames,
        if (linked != null) 'linked': linked!.toJson(),
        if (addedAt > 0) 'addedAt': addedAt,
        if (updatedAt > 0) 'u': updatedAt,
      };
}

/// Saved series, kept on this device and synced with your Vyse account (`manga_fav`).
class MangaFavorites {
  static const _key = 'manga.favorites';
  static const _linkedKey = 'manga.linked';
  static final items = ValueNotifier<List<Manga>>(const []);

  /// Bumps on any library change (including folder assignments or linked source updates).
  static final revision = ValueNotifier<int>(0);

  static final _meta = <String, MangaEntryMeta>{};
  static final _standaloneLinked = <String, Manga>{};
  static bool _loaded = false;

  /// Optional hook notified when incoming sync rows reference folder names.
  static Future<void> Function(Map<String, String> idToName)? onSyncedFolderHints;

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final prefs = await SharedPreferences.getInstance();
    final rawLinked = prefs.getString(_linkedKey);
    if (rawLinked != null) {
      try {
        final map = jsonDecode(rawLinked) as Map;
        _standaloneLinked.clear();
        for (final e in map.entries) {
          if (e.value is Map) {
            final m = Manga.fromJson(Map<String, dynamic>.from(e.value as Map));
            if (m.id.isNotEmpty) _standaloneLinked['${e.key}'] = m;
          }
        }
      } catch (_) {}
    }
    final raw = prefs.getString(_key);
    if (raw == null) return;
    try {
      final parsed = <Manga>[];
      _meta.clear();
      for (final item in (jsonDecode(raw) as List)) {
        if (item is! Map) continue;
        final j = Map<String, dynamic>.from(item);
        final m = Manga.fromJson(j);
        if (m.id.isEmpty) continue;
        parsed.add(m);
        final meta = MangaEntryMeta.fromJson(j);
        _meta[m.id] = meta;
        if (meta.linked != null) _standaloneLinked[m.id] = meta.linked!;
      }
      items.value = parsed;
    } catch (_) {
      // A corrupt list shouldn't break the tab.
    }
  }

  /// Reads them again (another profile's are in place).
  static Future<void> reload() async {
    _loaded = false;
    _meta.clear();
    _standaloneLinked.clear();
    items.value = const [];
    await load();
    revision.value++;
  }

  /// Whether [m] is in your saved Library (either favorited, in a folder, or imported).
  static bool has(Manga m) => items.value.any((f) => f.id == m.id);

  /// Whether [m] is explicitly marked ♥ Favorite.
  static bool isFavorite(Manga m) => has(m) && (_meta[m.id]?.favorite ?? true);

  /// Only the series explicitly marked ♥ Favorite (for the Manga home Favorites shelf).
  static List<Manga> get favorites => [for (final m in items.value) if (isFavorite(m)) m];

  static MangaEntryMeta metaOf(String id) => _meta[id] ?? const MangaEntryMeta();

  static List<String> foldersOf(String id) => _meta[id]?.folders ?? const [];

  /// Linked VyseTV source manga for an imported (`mihon:...`) or manually switched series.
  static Manga? linkedOf(String id) => _meta[id]?.linked ?? _standaloneLinked[id];

  /// Finds a saved series with the same id or normalised title.
  static Manga? findMatching({String? id, String? title}) {
    if (id != null) {
      for (final m in items.value) {
        if (m.id == id) return m;
      }
    }
    if (title != null && title.trim().isNotEmpty) {
      final norm = normalizeMangaTitle(title);
      if (norm.isNotEmpty) {
        for (final m in items.value) {
          if (normalizeMangaTitle(m.title) == norm) return m;
        }
      }
    }
    return null;
  }

  static Future<void> toggle(Manga m) async {
    await load();
    final now = DateTime.now().millisecondsSinceEpoch;
    if (isFavorite(m)) {
      final cur = _meta[m.id];
      final keepInLibrary = (cur != null && cur.folders.isNotEmpty) || m.id.startsWith('mihon:');
      if (keepInLibrary) {
        _meta[m.id] = (cur ?? const MangaEntryMeta()).copyWith(favorite: false, updatedAt: now);
      } else {
        items.value = items.value.where((f) => f.id != m.id).toList();
        _meta.remove(m.id);
      }
    } else if (has(m)) {
      _meta[m.id] = (_meta[m.id] ?? const MangaEntryMeta()).copyWith(favorite: true, updatedAt: now);
    } else {
      _meta[m.id] = (_meta[m.id] ?? const MangaEntryMeta()).copyWith(
        favorite: true,
        addedAt: _meta[m.id]?.addedAt != null && _meta[m.id]!.addedAt > 0 ? _meta[m.id]!.addedAt : now,
        updatedAt: now,
        linked: _standaloneLinked[m.id],
      );
      items.value = [m, ...items.value];
    }
    revision.value++;
    await _persist();
  }

  /// Removes [id] completely from the Library (all folders and Favorites).
  static Future<void> removeFromLibrary(String id) async {
    await load();
    if (!items.value.any((f) => f.id == id)) return;
    items.value = items.value.where((f) => f.id != id).toList();
    _meta.remove(id);
    revision.value++;
    await _persist();
  }

  /// Adds or updates [m] in the library, keeping or updating its folder assignments and metadata.
  static Future<void> put(
    Manga m, {
    List<String>? folders,
    List<String>? folderNames,
    Manga? linked,
    int? addedAt,
  }) async {
    await load();
    final now = DateTime.now().millisecondsSinceEpoch;
    final prev = _meta[m.id] ?? const MangaEntryMeta();
    _meta[m.id] = prev.copyWith(
      folders: folders,
      folderNames: folderNames,
      linked: linked ?? _standaloneLinked[m.id],
      addedAt: addedAt ?? (prev.addedAt > 0 ? prev.addedAt : now),
      updatedAt: now,
    );
    if (linked != null) _standaloneLinked[m.id] = linked;
    final existingIdx = items.value.indexWhere((f) => f.id == m.id);
    if (existingIdx >= 0) {
      final next = [...items.value];
      next[existingIdx] = _mergeMangaFields(next[existingIdx], m);
      items.value = next;
    } else {
      items.value = [m, ...items.value];
    }
    revision.value++;
    await _persist();
  }

  /// Assigns [m] to [folderIds] (adding [m] to the library without auto-favoriting when [m]
  /// wasn't saved yet and [folderIds] is non-empty).
  static Future<void> setFolders(Manga m, List<String> folderIds, {List<String>? folderNames}) async {
    await load();
    final clean = folderIds.where((f) => f.isNotEmpty).toSet().toList();
    final alreadyIn = has(m);
    if (!alreadyIn && clean.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final prev = _meta[m.id];
    _meta[m.id] = (prev ?? const MangaEntryMeta(favorite: false)).copyWith(
      folders: clean,
      folderNames: folderNames ?? const [],
      favorite: alreadyIn ? (prev?.favorite ?? true) : false,
      addedAt: prev != null && prev.addedAt > 0 ? prev.addedAt : now,
      updatedAt: now,
    );
    if (!alreadyIn) {
      items.value = [m, ...items.value];
    }
    revision.value++;
    await _persist();
  }

  /// Strips a deleted folder id from every saved series without removing the series themselves.
  static Future<void> stripFolder(String folderId, {bool removeSeries = false}) async {
    await load();
    final now = DateTime.now().millisecondsSinceEpoch;
    var changed = false;
    final toDrop = <String>{};
    for (final m in items.value) {
      final cur = _meta[m.id];
      if (cur == null || !cur.folders.contains(folderId)) continue;
      changed = true;
      final nextFolders = cur.folders.where((f) => f != folderId).toList();
      if (removeSeries && nextFolders.isEmpty) {
        toDrop.add(m.id);
        _meta.remove(m.id);
      } else {
        _meta[m.id] = cur.copyWith(folders: nextFolders, folderNames: const [], updatedAt: now);
      }
    }
    if (!changed) return;
    if (toDrop.isNotEmpty) {
      items.value = items.value.where((m) => !toDrop.contains(m.id)).toList();
    }
    revision.value++;
    await _persist();
  }

  /// Records the matched or user-chosen VyseTV source [linked] for [m].
  static Future<void> setLinked(Manga m, Manga? linked) async {
    await load();
    if (linked == null) {
      _standaloneLinked.remove(m.id);
    } else {
      _standaloneLinked[m.id] = linked;
    }
    if (_meta.containsKey(m.id)) {
      final now = DateTime.now().millisecondsSinceEpoch;
      _meta[m.id] = _meta[m.id]!.copyWith(
        linked: linked,
        clearLinked: linked == null,
        updatedAt: now,
      );
    }
    revision.value++;
    await _persist();
  }

  /// Batch-replaces or batch-upserts many library items in one persistence + notification pass.
  static Future<void> applyBatch({
    required List<(Manga, MangaEntryMeta)> entries,
    bool clearFirst = false,
  }) async {
    await load();
    final list = clearFirst ? <Manga>[] : [...items.value];
    if (clearFirst) _meta.clear();
    final indexById = {for (final (i, m) in list.indexed) m.id: i};

    for (final (m, meta) in entries) {
      final prev = _meta[m.id];
      final mergedFolders = <String>{...?prev?.folders, ...meta.folders}.toList();
      final mergedNames = <String>{...?prev?.folderNames, ...meta.folderNames}.toList();
      _meta[m.id] = MangaEntryMeta(
        folders: mergedFolders,
        folderNames: mergedNames,
        linked: meta.linked ?? prev?.linked ?? _standaloneLinked[m.id],
        favorite: prev != null ? (prev.favorite || meta.favorite) : meta.favorite,
        addedAt: prev != null && prev.addedAt > 0 ? prev.addedAt : meta.addedAt,
        updatedAt: math.max(prev?.updatedAt ?? 0, meta.updatedAt),
      );
      if (_meta[m.id]!.linked != null) _standaloneLinked[m.id] = _meta[m.id]!.linked!;
      final at = indexById[m.id];
      if (at != null) {
        list[at] = _mergeMangaFields(list[at], m);
      } else {
        indexById[m.id] = list.length;
        list.add(m);
      }
    }

    items.value = list;
    revision.value++;
    await _persist();
  }

  static Manga _mergeMangaFields(Manga existing, Manga incoming) => Manga(
        id: existing.id,
        title: existing.title.isNotEmpty ? existing.title : incoming.title,
        coverSmall: existing.coverSmall ?? incoming.coverSmall,
        coverNormal: existing.coverNormal ?? incoming.coverNormal,
        type: (existing.type?.isNotEmpty ?? false) ? existing.type : incoming.type,
        status: (existing.status?.isNotEmpty ?? false) ? existing.status : incoming.status,
        year: (existing.year?.isNotEmpty ?? false) ? existing.year : incoming.year,
        author: (existing.author?.isNotEmpty ?? false) ? existing.author : incoming.author,
        tags: existing.tags.isNotEmpty ? existing.tags : incoming.tags,
        synopsis: (existing.synopsis?.isNotEmpty ?? false) ? existing.synopsis : incoming.synopsis,
        url: existing.url.isNotEmpty ? existing.url : incoming.url,
      );

  static Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = jsonEncode([
      for (final m in items.value) (_meta[m.id] ?? const MangaEntryMeta()).attachTo(m),
    ]);
    await prefs.setString(_key, encoded);
    await prefs.setString(
      _linkedKey,
      jsonEncode({for (final e in _standaloneLinked.entries) e.key: e.value.toJson()}),
    );
  }

  // ── account sync ──

  static Future<Map<String, Map<String, dynamic>>> syncSnapshot() async {
    await load();
    return {
      for (final m in items.value) m.id: (_meta[m.id] ?? const MangaEntryMeta()).attachTo(m),
    };
  }

  static Future<void> syncApply(String id, Map<String, dynamic>? data) async {
    await load();
    final rest = items.value.where((f) => f.id != id).toList();
    if (data == null) {
      _meta.remove(id);
    } else {
      try {
        final m = Manga.fromJson(data);
        if (m.id.isNotEmpty) {
          final meta = MangaEntryMeta.fromJson(data);
          _meta[m.id] = meta;
          if (meta.linked != null) _standaloneLinked[m.id] = meta.linked!;
          rest.insert(0, m);
          if (meta.folders.isNotEmpty && meta.folderNames.isNotEmpty && onSyncedFolderHints != null) {
            final hints = <String, String>{};
            for (var i = 0; i < meta.folders.length && i < meta.folderNames.length; i++) {
              hints[meta.folders[i]] = meta.folderNames[i];
            }
            if (hints.isNotEmpty) await onSyncedFolderHints!(hints);
          }
        }
      } catch (_) {}
    }
    items.value = rest;
    revision.value++;
    await _persist();
  }
}

/// A reading-history row: which series, where the reader left off, and which chapters were read.
class MangaProgress {
  const MangaProgress(
    this.manga,
    this.chapterIndex,
    this.page,
    this.chapterLabel, {
    this.chapterNum,
    this.readUpTo,
    this.readNumbers = const [],
    this.completedCurrent = false,
    this.lastReadMs = 0,
  });

  final Manga manga;
  final int chapterIndex;
  final int page;
  final String? chapterLabel;
  final double? chapterNum;
  final double? readUpTo;
  final List<double> readNumbers;

  /// True when the saved chapter itself was already finished (e.g. caught up in a Mihon backup),
  /// so if a newer chapter exists in [order] after it, "Continue" advances to that newer chapter.
  final bool completedCurrent;
  final int lastReadMs;

  /// Where the saved chapter sits in [order] (a [readingOrder]): matched by exact name first,
  /// then by chapter number (so progress imported from Mihon or switched across sources lands on
  /// the exact chapter), and finally by [chapterIndex].
  int indexIn(List<MangaChapter> order) {
    if (order.isEmpty) return 0;
    final matched = _rawMatchIn(order);
    if (completedCurrent && matched >= 0 && matched + 1 < order.length) {
      return matched + 1;
    }
    return matched.clamp(0, order.length - 1);
  }

  /// Page to resume at when opening `order[indexIn(order)]`.
  int pageIn(List<MangaChapter> order) {
    if (order.isEmpty) return 0;
    final matched = _rawMatchIn(order);
    if (completedCurrent && matched >= 0) return 0;
    return page;
  }

  /// True when every chapter currently in [order] has already been read.
  bool isCaughtUpIn(List<MangaChapter> order) {
    if (order.isEmpty || !completedCurrent) return false;
    final matched = _rawMatchIn(order);
    return matched >= order.length - 1;
  }

  /// Whether `order[index]` should display a read checkmark (`✓`).
  bool isChapterRead(List<MangaChapter> order, int index) {
    if (index < 0 || index >= order.length) return false;
    final ch = order[index];
    final num = chapterNumber(ch);
    if (num != null) {
      if (readNumbers.any((r) => (r - num).abs() < 0.001)) return true;
      if (readUpTo != null && num <= readUpTo! + 0.001) {
        // Unless this is the actively-being-read unfinished chapter
        final curIdx = indexIn(order);
        if (!isCaughtUpIn(order) && index == curIdx && !completedCurrent) return false;
        return true;
      }
    }
    final cur = indexIn(order);
    if (isCaughtUpIn(order)) return index <= cur;
    return index < cur;
  }

  int _rawMatchIn(List<MangaChapter> order) {
    final want = chapterLabel?.trim() ?? '';
    bool named(MangaChapter c) => c.label == want || c.rawName.trim() == want || c.name?.trim() == want;
    final here = chapterIndex >= 0 && chapterIndex < order.length;
    if (want.isNotEmpty) {
      if (here && named(order[chapterIndex])) return chapterIndex;
      final byName = order.indexWhere(named);
      if (byName >= 0) return byName;
    }
    final targetNum = chapterNum ?? (want.isEmpty ? null : chapterNumber(MangaChapter.fromRaw('', want, '')));
    if (targetNum != null) {
      if (here) {
        final hn = chapterNumber(order[chapterIndex]);
        if (hn != null && (hn - targetNum).abs() < 0.001) return chapterIndex;
      }
      for (var i = 0; i < order.length; i++) {
        final cn = chapterNumber(order[i]);
        if (cn != null && (cn - targetNum).abs() < 0.001) return i;
      }
    }
    return chapterIndex;
  }

  static int _int(Map<String, dynamic> j, List<String> keys) {
    for (final k in keys) {
      final v = j[k];
      if (v is num) return v.toInt();
      if (v is String && int.tryParse(v) != null) return int.parse(v);
    }
    return 0;
  }

  static double? _double(Object? v) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v);
    return null;
  }

  static MangaProgress? tryParse(Map<String, dynamic> j) {
    try {
      final raw = j['manga'];
      final manga = Manga.fromJson(raw is Map ? Map<String, dynamic>.from(raw) : j);
      if (manga.id.isEmpty) return null;
      final label = j['chapterName'] ?? j['chapterTitle'] ?? j['lastChapter'];
      final rawReads = j['readNumbers'];
      return MangaProgress(
        manga,
        _int(j, const ['chapterIndex', 'chapter', 'lastChapterIndex']),
        _int(j, const ['pageIndex', 'page', 'lastPage']),
        label is String ? label : null,
        chapterNum: _double(j['chapterNumber']),
        readUpTo: _double(j['readUpTo']),
        readNumbers: rawReads is List
            ? [for (final x in rawReads) if (_double(x) case final d?) d]
            : const [],
        completedCurrent: j['completedCurrent'] == true,
        lastReadMs: _int(j, const ['t']),
      );
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> toSyncRow() => {
        'manga': manga.toJson(),
        'chapterIndex': chapterIndex,
        'pageIndex': page,
        'chapterName': chapterLabel,
        if (chapterNum != null) 'chapterNumber': chapterNum,
        if (readUpTo != null) 'readUpTo': readUpTo,
        if (readNumbers.isNotEmpty) 'readNumbers': readNumbers.length > 2500 ? readNumbers.sublist(readNumbers.length - 2500) : readNumbers,
        if (completedCurrent) 'completedCurrent': true,
        't': lastReadMs,
      };
}

/// Reading history, newest first. Bumped whenever the reader saves progress so shelves refresh.
///
/// Alongside the scraper's own history it keeps a synced copy with "last read" times and read
/// chapter numbers, so the account can bring progress from other devices and Mihon backups.
class MangaHistory {
  static final revision = ValueNotifier(0);
  static const _syncKey = 'manga.history.synced';
  static Map<String, Map<String, dynamic>>? _synced; // manga id -> row with 't'

  static Future<Map<String, Map<String, dynamic>>> _rows() async {
    if (_synced != null) return _synced!;
    final prefs = await SharedPreferences.getInstance();
    try {
      final raw = prefs.getString(_syncKey);
      _synced = raw == null
          ? {}
          : {for (final e in (jsonDecode(raw) as Map<String, dynamic>).entries) e.key: Map<String, dynamic>.from(e.value as Map)};
    } catch (_) {
      _synced = {};
    }
    return _synced!;
  }

  /// Forgets what was read (another profile's history is in place).
  static void reload() {
    _synced = null;
    revision.value++;
  }

  static Future<void> _saveRows() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_syncKey, jsonEncode(_synced ?? const {}));
  }

  static Future<List<MangaProgress>> load() async {
    final synced = await _rows();
    final rows = await mangaService.getReadingHistory();
    final seen = <String>{};
    final newest = synced.entries.toList()..sort((a, b) => ((b.value['t'] as num?) ?? 0).compareTo((a.value['t'] as num?) ?? 0));
    return [
      for (final e in newest)
        if (MangaProgress.tryParse(e.value) case final p? when seen.add(p.manga.id)) p,
      for (final r in rows.map(MangaProgress.tryParse).nonNulls)
        if (seen.add(r.manga.id)) r,
    ];
  }

  // ── account sync ──

  static Future<Map<String, Map<String, dynamic>>> syncSnapshot() async {
    final synced = await _rows();
    final out = <String, Map<String, dynamic>>{...synced};
    for (final p in await load()) {
      out.putIfAbsent(p.manga.id, () => p.toSyncRow());
    }
    return out;
  }

  /// Combines reading progress from two devices so read chapter marks from both are kept while
  /// the newer reading position wins.
  static Map<String, dynamic> syncMerge(Map<String, dynamic> mine, Map<String, dynamic> theirs) {
    final pMine = MangaProgress.tryParse(mine);
    final pTheirs = MangaProgress.tryParse(theirs);
    if (pMine == null) return theirs;
    if (pTheirs == null) return mine;

    final tMine = (mine['t'] as num?)?.toInt() ?? 0;
    final tTheirs = (theirs['t'] as num?)?.toInt() ?? 0;
    final win = tTheirs > tMine ? pTheirs : pMine;
    final combinedReads = <double>{...pMine.readNumbers, ...pTheirs.readNumbers}.toList()..sort();
    double? maxReadUpTo = pMine.readUpTo;
    if (pTheirs.readUpTo != null && (maxReadUpTo == null || pTheirs.readUpTo! > maxReadUpTo)) {
      maxReadUpTo = pTheirs.readUpTo;
    }
    return MangaProgress(
      win.manga,
      win.chapterIndex,
      win.page,
      win.chapterLabel,
      chapterNum: win.chapterNum,
      readUpTo: maxReadUpTo,
      readNumbers: combinedReads,
      completedCurrent: win.completedCurrent,
      lastReadMs: math.max(tMine, tTheirs),
    ).toSyncRow();
  }

  static Future<void> syncApply(String id, Map<String, dynamic>? data) async {
    final synced = await _rows();
    if (data == null) {
      synced.remove(id);
      try {
        await mangaService.removeHistory(id);
      } catch (_) {}
    } else {
      final existing = synced[id];
      synced[id] = existing != null ? syncMerge(existing, data) : data;
    }
    await _saveRows();
    revision.value++;
  }

  static Future<MangaProgress?> forManga(Manga m) async {
    for (final p in await load()) {
      if (p.manga.id == m.id) return p;
    }
    return null;
  }

  static Future<void> save(Manga m, int chapterIndex, int page, List<MangaChapter> chapters) async {
    await mangaService.saveProgress(m, chapterIndex, page, chapters);
    final rows = await _rows();
    final prev = rows[m.id] == null ? null : MangaProgress.tryParse(rows[m.id]!);
    final inBounds = chapterIndex >= 0 && chapterIndex < chapters.length;
    final curChapter = inBounds ? chapters[chapterIndex] : null;
    final curNum = curChapter == null ? null : chapterNumber(curChapter);

    // Every chapter before chapterIndex in reading order counts as read, merged with any prior read marks.
    final reads = <double>{...?prev?.readNumbers};
    double? readUpTo = prev?.readUpTo;
    for (var i = 0; i < chapterIndex && i < chapters.length; i++) {
      final n = chapterNumber(chapters[i]);
      if (n != null) {
        reads.add(n);
        if (readUpTo == null || n > readUpTo) readUpTo = n;
      }
    }
    final sortedReads = reads.toList()..sort();

    rows[m.id] = MangaProgress(
      m,
      chapterIndex,
      page,
      curChapter?.label,
      chapterNum: curNum,
      readUpTo: readUpTo,
      readNumbers: sortedReads,
      completedCurrent: false,
      lastReadMs: DateTime.now().millisecondsSinceEpoch,
    ).toSyncRow();
    await _saveRows();
    revision.value++;
  }

  /// Batch-writes imported reading progress rows (merging with existing progress unless
  /// [clearFirst] is true).
  static Future<void> applyImportedBatch(
    List<MangaProgress> imported, {
    bool clearFirst = false,
  }) async {
    final rows = await _rows();
    if (clearFirst) rows.clear();
    for (final p in imported) {
      final incoming = p.toSyncRow();
      final existing = rows[p.manga.id];
      if (existing == null) {
        rows[p.manga.id] = incoming;
      } else {
        // When merging a backup, also let higher chapter progress win even if the backup timestamp is older.
        final prev = MangaProgress.tryParse(existing);
        final prevNum = prev?.chapterNum ?? prev?.readUpTo ?? -1;
        final nextNum = p.chapterNum ?? p.readUpTo ?? -1;
        if (nextNum > prevNum) {
          final bumped = {...incoming, 't': math.max(p.lastReadMs, (existing['t'] as num?)?.toInt() ?? 0)};
          rows[p.manga.id] = syncMerge(existing, bumped);
        } else {
          rows[p.manga.id] = syncMerge(existing, incoming);
        }
      }
    }
    await _saveRows();
    revision.value++;
  }

  static Future<void> remove(Manga m) async {
    await mangaService.removeHistory(m.id);
    (await _rows()).remove(m.id);
    await _saveRows();
    revision.value++;
  }
}

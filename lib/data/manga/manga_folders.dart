// Manga folders (categories), kept on this device and synced with your Vyse account
// (`manga_folder`), plus importing and exporting Mihon / Tachiyomi backups.

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/manga/manga.dart';
import '../account/account_sync.dart';
import 'manga_library.dart';
import 'mihon_backup.dart';

@immutable
class MangaFolder {
  const MangaFolder({
    required this.id,
    required this.name,
    required this.order,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String name;
  final int order;
  final int createdAt;
  final int updatedAt;

  MangaFolder copyWith({String? name, int? order, int? updatedAt}) => MangaFolder(
        id: id,
        name: name ?? this.name,
        order: order ?? this.order,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'order': order,
        'c': createdAt,
        'u': updatedAt,
      };

  static MangaFolder? fromJson(Map<String, dynamic> j) {
    final id = j['id'];
    final name = '${j['name'] ?? ''}'.trim();
    if (id is! String || id.isEmpty || name.isEmpty) return null;
    return MangaFolder(
      id: id,
      name: name,
      order: (j['order'] as num?)?.toInt() ?? 0,
      createdAt: (j['c'] as num?)?.toInt() ?? 0,
      updatedAt: (j['u'] as num?)?.toInt() ?? 0,
    );
  }

  /// Deterministic id from a folder's initial name so importing the same Mihon category across
  /// devices produces the same folder key.
  static String idForName(String name) {
    final clean = name.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    var h = 0x811c9dc5;
    for (final b in utf8.encode(clean)) {
      h = ((h ^ b) * 0x01000193) & 0xFFFFFFFF;
    }
    final slug = clean.replaceAll(RegExp(r'[^a-z0-9]+'), '_').replaceAll(RegExp(r'^_+|_+$'), '');
    final short = slug.length > 24 ? slug.substring(0, 24) : slug;
    return 'f_${short.isEmpty ? 'cat' : short}_${h.toRadixString(16).padLeft(8, '0')}';
  }
}

/// User-created and Mihon-imported manga folders, ordered by [MangaFolder.order].
abstract final class MangaFolders {
  static const _key = 'manga.folders';
  static final items = ValueNotifier<List<MangaFolder>>(const []);
  static final revision = ValueNotifier<int>(0);
  static bool _loaded = false;

  static SyncSource get syncSource => SyncSource(
        kind: 'manga_folder',
        snapshot: syncSnapshot,
        apply: syncApply,
        changes: revision,
        timeOf: (d) => (d['u'] as num?)?.toInt(),
      );

  static Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    MangaFavorites.onSyncedFolderHints = ensureHinted;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return;
    try {
      final decoded = jsonDecode(raw);
      final parsed = <MangaFolder>[];
      if (decoded is List) {
        for (final x in decoded) {
          if (x is Map) {
            final f = MangaFolder.fromJson(Map<String, dynamic>.from(x));
            if (f != null) parsed.add(f);
          }
        }
      } else if (decoded is Map) {
        for (final v in decoded.values) {
          if (v is Map) {
            final f = MangaFolder.fromJson(Map<String, dynamic>.from(v));
            if (f != null) parsed.add(f);
          }
        }
      }
      items.value = _sorted(parsed);
    } catch (_) {}
  }

  /// Reads folders again (another profile's data is now in place).
  static Future<void> reload() async {
    _loaded = false;
    items.value = const [];
    await load();
    revision.value++;
  }

  static List<MangaFolder> _sorted(Iterable<MangaFolder> list) {
    final out = [...list];
    out.sort((a, b) => a.order != b.order ? a.order.compareTo(b.order) : a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return out;
  }

  static MangaFolder? byId(String id) {
    for (final f in items.value) {
      if (f.id == id) return f;
    }
    return null;
  }

  static MangaFolder? byName(String name) {
    final low = name.trim().toLowerCase();
    if (low.isEmpty) return null;
    for (final f in items.value) {
      if (f.name.trim().toLowerCase() == low) return f;
    }
    return null;
  }

  /// Series belonging to [folderId] (`null` = all library series, `''` = uncategorised / Default).
  static List<Manga> seriesIn(String? folderId) {
    final all = MangaFavorites.items.value;
    if (folderId == null) return all;
    if (folderId.isEmpty) {
      final validIds = {for (final f in items.value) f.id};
      return [
        for (final m in all)
          if (!MangaFavorites.foldersOf(m.id).any(validIds.contains)) m,
      ];
    }
    return [
      for (final m in all)
        if (MangaFavorites.foldersOf(m.id).contains(folderId)) m,
    ];
  }

  /// Creates a folder (or returns the existing one if a folder with that name already exists).
  static Future<MangaFolder> create(String rawName) async {
    await load();
    final name = rawName.trim();
    if (name.isEmpty) throw ArgumentError('Folder name cannot be empty.');
    final existing = byName(name);
    if (existing != null) return existing;

    final now = DateTime.now().millisecondsSinceEpoch;
    var id = MangaFolder.idForName(name);
    while (byId(id) != null) {
      id = '${id}_${now.toRadixString(36)}';
    }
    final nextOrder = items.value.isEmpty ? 0 : (items.value.map((f) => f.order).reduce(math.max) + 1);
    final folder = MangaFolder(id: id, name: name, order: nextOrder, createdAt: now, updatedAt: now);
    items.value = _sorted([...items.value, folder]);
    revision.value++;
    await _persist();
    return folder;
  }

  static Future<void> rename(String id, String rawName) async {
    await load();
    final name = rawName.trim();
    if (name.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    var changed = false;
    items.value = [
      for (final f in items.value)
        if (f.id == id)
          () {
            changed = true;
            return f.copyWith(name: name, updatedAt: now);
          }()
        else
          f,
    ];
    if (!changed) return;
    revision.value++;
    await _persist();
  }

  /// Moves folder [id] earlier (`delta < 0`) or later (`delta > 0`) in the tab strip.
  static Future<void> move(String id, int delta) async {
    await load();
    final list = [...items.value];
    final idx = list.indexWhere((f) => f.id == id);
    if (idx < 0) return;
    final target = (idx + delta).clamp(0, list.length - 1);
    if (target == idx) return;
    final moved = list.removeAt(idx);
    list.insert(target, moved);
    final now = DateTime.now().millisecondsSinceEpoch;
    items.value = [for (final (i, f) in list.indexed) f.copyWith(order: i, updatedAt: now)];
    revision.value++;
    await _persist();
  }

  /// Deletes folder [id]. Series inside stay in your library (uncategorised) unless
  /// [removeSeries] is true.
  static Future<void> delete(String id, {bool removeSeries = false}) async {
    await load();
    final before = items.value.length;
    items.value = items.value.where((f) => f.id != id).toList();
    if (items.value.length == before) return;
    await MangaFavorites.stripFolder(id, removeSeries: removeSeries);
    revision.value++;
    await _persist();
  }

  /// Batch-ensures [namesInOrder] exist (optionally clearing existing folders first) and returns
  /// a case-insensitive map of `lowerCaseName -> MangaFolder`.
  static Future<Map<String, MangaFolder>> ensureBatch(
    List<String> namesInOrder, {
    bool clearFirst = false,
  }) async {
    await load();
    final list = clearFirst ? <MangaFolder>[] : [...items.value];
    final byLow = {for (final f in list) f.name.trim().toLowerCase(): f};
    final usedIds = {for (final f in list) f.id};
    final now = DateTime.now().millisecondsSinceEpoch;
    var nextOrder = list.isEmpty ? 0 : (list.map((f) => f.order).reduce(math.max) + 1);

    for (final raw in namesInOrder) {
      final name = raw.trim();
      if (name.isEmpty) continue;
      final low = name.toLowerCase();
      if (byLow.containsKey(low)) continue;
      var id = MangaFolder.idForName(name);
      var salt = 1;
      while (!usedIds.add(id)) {
        id = '${MangaFolder.idForName(name)}_${salt++}';
      }
      final f = MangaFolder(id: id, name: name, order: nextOrder++, createdAt: now, updatedAt: now);
      list.add(f);
      byLow[low] = f;
    }

    items.value = _sorted(list);
    revision.value++;
    await _persist();
    return byLow;
  }

  /// Self-heals missing folder definitions when synced `manga_fav` items arrive before
  /// `manga_folder` rows.
  static Future<void> ensureHinted(Map<String, String> idToName) async {
    await load();
    if (idToName.isEmpty) return;
    final list = [...items.value];
    final have = {for (final f in list) f.id};
    final now = DateTime.now().millisecondsSinceEpoch;
    var nextOrder = list.isEmpty ? 0 : (list.map((f) => f.order).reduce(math.max) + 1);
    var added = false;
    for (final e in idToName.entries) {
      final name = e.value.trim();
      if (e.key.isEmpty || name.isEmpty || !have.add(e.key)) continue;
      list.add(MangaFolder(id: e.key, name: name, order: nextOrder++, createdAt: now, updatedAt: now));
      added = true;
    }
    if (!added) return;
    items.value = _sorted(list);
    await _persist();
  }

  static Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode([for (final f in items.value) f.toJson()]));
  }

  // ── account sync ──

  static Future<Map<String, Map<String, dynamic>>> syncSnapshot() async {
    await load();
    return {for (final f in items.value) f.id: f.toJson()};
  }

  static Future<void> syncApply(String id, Map<String, dynamic>? data) async {
    await load();
    final rest = items.value.where((f) => f.id != id).toList();
    if (data != null) {
      final parsed = MangaFolder.fromJson({'id': id, ...data});
      if (parsed != null) rest.add(parsed);
    } else {
      await MangaFavorites.stripFolder(id);
    }
    items.value = _sorted(rest);
    revision.value++;
    await _persist();
  }
}

/// Summary of a parsed Mihon / Tachiyomi backup before importing into VyseTV.
class MihonImportPlan {
  const MihonImportPlan({
    required this.backup,
    required this.fileName,
    required this.librarySeriesCount,
    required this.folderNames,
    required this.newFolderNames,
    required this.progressSeriesCount,
    required this.historyOnlyCount,
  });

  final MihonBackup backup;
  final String fileName;
  final int librarySeriesCount;
  final List<String> folderNames;
  final List<String> newFolderNames;
  final int progressSeriesCount;
  final int historyOnlyCount;

  bool get isEmpty => librarySeriesCount == 0 && folderNames.isEmpty && progressSeriesCount == 0;
}

/// Result summary returned after applying a [MihonImportPlan].
class MihonImportResult {
  const MihonImportResult({
    required this.seriesImported,
    required this.foldersImported,
    required this.progressImported,
  });

  final int seriesImported;
  final int foldersImported;
  final int progressImported;
}

/// High-level coordinator for previewing, importing, and exporting Mihon / Tachiyomi backups.
abstract final class MihonBackupService {
  /// Parses [bytes] and builds a preview plan comparing against what's currently in VyseTV.
  static Future<MihonImportPlan> plan(Uint8List bytes, {String fileName = 'backup.tachibk'}) async {
    await Future.wait([MangaFolders.load(), MangaFavorites.load()]);
    final backup = MihonBackup.decode(bytes);

    final catNames = <String>[];
    final seen = <String>{};
    for (final c in backup.categories) {
      final n = c.name.trim();
      if (n.isNotEmpty && seen.add(n.toLowerCase())) catNames.add(n);
    }
    for (final m in backup.manga) {
      for (final f in m.folderNames) {
        if (seen.add(f.toLowerCase())) catNames.add(f);
      }
    }

    final existingLow = {for (final f in MangaFolders.items.value) f.name.trim().toLowerCase()};
    final newFolders = [for (final n in catNames) if (!existingLow.contains(n.toLowerCase())) n];
    final favCount = backup.libraryManga.length;
    final progCount = backup.withProgressCount;
    final historyOnly = backup.manga.where((m) => !m.favorite && m.extractProgress() != null).length;

    return MihonImportPlan(
      backup: backup,
      fileName: fileName,
      librarySeriesCount: favCount,
      folderNames: catNames,
      newFolderNames: newFolders,
      progressSeriesCount: progCount,
      historyOnlyCount: historyOnly,
    );
  }

  /// Applies [plan] into `MangaFolders`, `MangaFavorites`, and `MangaHistory` in fast batch writes,
  /// automatically triggering `AccountSync` when signed in.
  static Future<MihonImportResult> apply(
    MihonImportPlan plan, {
    bool importLibraryAndFolders = true,
    bool importProgress = true,
    bool replaceExisting = false,
  }) async {
    await Future.wait([MangaFolders.load(), MangaFavorites.load()]);
    final now = DateTime.now().millisecondsSinceEpoch;

    var foldersCount = 0;
    var seriesCount = 0;
    var progressCount = 0;

    Map<String, MangaFolder> folderByLow = {
      for (final f in MangaFolders.items.value) f.name.trim().toLowerCase(): f,
    };

    if (importLibraryAndFolders) {
      folderByLow = await MangaFolders.ensureBatch(
        plan.folderNames,
        clearFirst: replaceExisting,
      );
      foldersCount = plan.folderNames.length;
    }

    // Build map of existing series by normalised title so re-importing merges cleanly without duplicates.
    final existingByTitle = <String, Manga>{};
    if (!replaceExisting) {
      for (final m in MangaFavorites.items.value) {
        final norm = normalizeMangaTitle(m.title);
        if (norm.isNotEmpty) existingByTitle.putIfAbsent(norm, () => m);
      }
      for (final p in await MangaHistory.load()) {
        final norm = normalizeMangaTitle(p.manga.title);
        if (norm.isNotEmpty) existingByTitle.putIfAbsent(norm, () => p.manga);
      }
    }

    final batchEntries = <(Manga, MangaEntryMeta)>[];
    final batchProgress = <MangaProgress>[];
    final seenSeriesIds = <String>{};

    for (final bm in plan.backup.manga) {
      final norm = normalizeMangaTitle(bm.title);
      final existing = existingByTitle[norm];
      final manga = bm.toManga(existingId: existing?.id);

      if (importLibraryAndFolders && bm.favorite) {
        final folderIds = <String>[];
        final folderNames = <String>[];
        for (final fn in bm.folderNames) {
          final resolved = folderByLow[fn.trim().toLowerCase()];
          if (resolved != null && !folderIds.contains(resolved.id)) {
            folderIds.add(resolved.id);
            folderNames.add(resolved.name);
          }
        }
        batchEntries.add((
          manga,
          MangaEntryMeta(
            folders: folderIds,
            folderNames: folderNames,
            favorite: false,
            addedAt: bm.dateAdded > 0 ? bm.dateAdded : now,
            updatedAt: now,
          ),
        ));
        if (seenSeriesIds.add(manga.id)) seriesCount++;
      }

      if (importProgress) {
        final extracted = bm.extractProgress();
        if (extracted != null) {
          batchProgress.add(MangaProgress(
            manga,
            extracted.chapterIndex,
            extracted.pageIndex,
            extracted.chapterLabel,
            chapterNum: extracted.chapterNumber,
            readUpTo: extracted.readUpTo,
            readNumbers: extracted.readNumbers,
            completedCurrent: extracted.completedCurrent,
            lastReadMs: extracted.lastReadMs,
          ));
          progressCount++;
        }
      }
    }

    if (importLibraryAndFolders) {
      await MangaFavorites.applyBatch(entries: batchEntries, clearFirst: replaceExisting);
    }
    if (importProgress) {
      await MangaHistory.applyImportedBatch(batchProgress, clearFirst: replaceExisting);
    }

    return MihonImportResult(
      seriesImported: seriesCount,
      foldersImported: foldersCount,
      progressImported: progressCount,
    );
  }

  /// Exports VyseTV's current folders, saved library, and reading progress into a Mihon-compatible
  /// `.tachibk` archive (`gzipped: true` by default).
  static Future<Uint8List> export({bool gzipped = true}) async {
    await Future.wait([MangaFolders.load(), MangaFavorites.load()]);
    final folders = MangaFolders.items.value;
    final favs = MangaFavorites.items.value;
    final historyList = await MangaHistory.load();
    final progressById = {for (final p in historyList) p.manga.id: p};

    // Assign 1-based category id == order so both modern Mihon (reads `id`) and older Tachiyomi
    // (reads `order`) map every category reference identically.
    final catByFolderId = <String, int>{};
    final backupCategories = <MihonBackupCategory>[];
    for (final (i, f) in folders.indexed) {
      final code = i + 1;
      catByFolderId[f.id] = code;
      backupCategories.add(MihonBackupCategory(name: f.name, order: code, id: code));
    }

    final exportedIds = <String>{};
    final backupManga = <MihonBackupManga>[];

    MihonBackupManga buildMangaEntry(Manga m, {required bool favorite, MangaEntryMeta? meta, MangaProgress? prog}) {
      final catRefs = <int>[
        if (meta != null)
          for (final fid in meta.folders)
            if (catByFolderId[fid] case final code?) code,
      ];

      final chapters = <MihonBackupChapter>[];
      final history = <MihonBackupHistory>[];
      if (prog != null) {
        final readSet = <double>{...prog.readNumbers};
        if (prog.readUpTo != null && prog.readUpTo! >= 1 && readSet.isEmpty) {
          final cap = math.min(prog.readUpTo!.floor(), 2500);
          for (var n = 1; n <= cap; n++) {
            readSet.add(n.toDouble());
          }
          if (prog.readUpTo! != prog.readUpTo!.floorToDouble()) readSet.add(prog.readUpTo!);
        }
        final curNum = prog.chapterNum ??
            (prog.chapterLabel == null ? null : MihonBackupChapter.chapterNumberFromName(prog.chapterLabel!));
        if (curNum != null && prog.completedCurrent) readSet.add(curNum);

        final allNums = <double>{...readSet, ?curNum}.toList()..sort();
        for (final (idx, num) in allNums.indexed) {
          final isCurUnfinished = curNum != null && (num - curNum).abs() < 0.001 && !prog.completedCurrent;
          final isRead = readSet.any((r) => (r - num).abs() < 0.001) && !isCurUnfinished;
          final short = num == num.roundToDouble() ? num.toInt().toString() : num.toString();
          final chUrl = '/chapters/${m.id}/$short';
          chapters.add(MihonBackupChapter(
            url: chUrl,
            name: isCurUnfinished && (prog.chapterLabel?.isNotEmpty ?? false) ? prog.chapterLabel! : 'Chapter $short',
            read: isRead,
            lastPageRead: isCurUnfinished ? prog.page : 0,
            chapterNumber: num,
            sourceOrder: allNums.length - 1 - idx,
            lastModifiedAt: prog.lastReadMs,
          ));
          if (curNum != null && (num - curNum).abs() < 0.001 && prog.lastReadMs > 0) {
            history.add(MihonBackupHistory(url: chUrl, lastRead: prog.lastReadMs));
          }
        }
        if (allNums.isEmpty && (prog.chapterLabel?.isNotEmpty ?? false)) {
          final chUrl = '/chapters/${m.id}/${prog.chapterIndex}';
          chapters.add(MihonBackupChapter(
            url: chUrl,
            name: prog.chapterLabel!,
            read: prog.completedCurrent,
            lastPageRead: prog.completedCurrent ? 0 : prog.page,
            sourceOrder: 0,
            lastModifiedAt: prog.lastReadMs,
          ));
          if (prog.lastReadMs > 0) {
            history.add(MihonBackupHistory(url: chUrl, lastRead: prog.lastReadMs));
          }
        }
      }

      return MihonBackupManga(
        source: 0,
        url: m.url.isNotEmpty ? m.url : '/series/${m.id}',
        title: m.title,
        author: m.author,
        description: m.synopsis,
        genres: m.tags,
        status: mihonStatusCode(m.status),
        thumbnailUrl: m.cover,
        dateAdded: meta?.addedAt ?? 0,
        chapters: chapters,
        categoryRefs: catRefs,
        favorite: favorite,
        history: history,
      );
    }

    for (final m in favs) {
      if (!exportedIds.add(m.id)) continue;
      backupManga.add(buildMangaEntry(
        m,
        favorite: true,
        meta: MangaFavorites.metaOf(m.id),
        prog: progressById[m.id],
      ));
    }

    // Include non-favorited reading-history items with `favorite: false`, matching Mihon's own backups.
    for (final p in historyList) {
      if (!exportedIds.add(p.manga.id)) continue;
      backupManga.add(buildMangaEntry(p.manga, favorite: false, prog: p));
    }

    return MihonBackup.encode(
      categories: backupCategories,
      manga: backupManga,
      sources: const {0: 'VyseTV'},
      gzipped: gzipped,
    );
  }
}

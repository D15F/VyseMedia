// Mihon and Tachiyomi backups (.tachibk, .proto.gz, .json.gz, .json): reading a backup's folders,
// series, metadata and read chapters into VyseTV, and writing VyseTV's manga library back out as a
// .tachibk archive Mihon can restore.
//
// Modern backups (Tachiyomi 0.14+ and Mihon) are gzipped Protocol Buffers (eu.kanade.tachiyomi.data
// .backup.models.Backup); older Tachiyomi backups are JSON (version 2). Both are decoded directly
// in Dart without generated code or native plugins.

import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:math' as math;
import 'dart:typed_data';

import '../../models/manga/manga.dart';
import '../../models/manga/manga_chapter.dart';
import 'manga_library.dart' as manga_lib show chapterNumber;

/// Status codes used by Tachiyomi / Mihon's SManga model.
String? mihonStatusLabel(int? code) => switch (code) {
  1 => 'Ongoing',
  2 => 'Completed',
  3 => 'Licensed',
  4 => 'Publishing finished',
  5 => 'Cancelled',
  6 => 'On hiatus',
  _ => null,
};

int mihonStatusCode(String? status) {
  final s = status?.trim().toLowerCase() ?? '';
  if (s.isEmpty) return 0;
  if (s.contains('ongoing') || s.contains('releasing')) return 1;
  if (s.contains('publish') && s.contains('finish')) return 4;
  if (s.contains('complet') || s.contains('finished')) return 2;
  if (s.contains('licens')) return 3;
  if (s.contains('cancel') || s.contains('discontinued')) return 5;
  if (s.contains('hiatus') || s.contains('paused')) return 6;
  return 0;
}

/// One folder (category) inside a Mihon / Tachiyomi backup.
class MihonBackupCategory {
  const MihonBackupCategory({
    required this.name,
    required this.order,
    this.id,
    this.flags = 0,
  });

  final String name;
  final int order;

  /// Explicit category id in Mihon 0.16.4+ (@ProtoNumber(3)); null in older Tachiyomi backups
  /// where [BackupManga.categories] holds [order] instead.
  final int? id;
  final int flags;
}

/// One chapter entry inside a Mihon / Tachiyomi backup.
class MihonBackupChapter {
  const MihonBackupChapter({
    required this.url,
    required this.name,
    this.scanlator,
    this.read = false,
    this.bookmark = false,
    this.lastPageRead = 0,
    this.dateFetch = 0,
    this.dateUpload = 0,
    this.chapterNumber,
    this.sourceOrder = 0,
    this.lastModifiedAt = 0,
  });

  final String url;
  final String name;
  final String? scanlator;
  final bool read;
  final bool bookmark;
  final int lastPageRead;
  final int dateFetch;
  final int dateUpload;

  /// Null when Mihon recorded `< 0` (unrecognised chapter number).
  final double? chapterNumber;
  final int sourceOrder;
  final int lastModifiedAt;

  /// Resolved chapter number: Mihon's own, else parsed from [name].
  double? get resolvedNumber =>
      chapterNumber ??
      chapterNumberFromName(name);

  static double? chapterNumberFromName(String raw) {
    if (raw.trim().isEmpty) return null;
    return manga_lib.chapterNumber(MangaChapter.fromRaw('', raw, ''));
  }
}

/// One reading-history timestamp inside a Mihon backup.
class MihonBackupHistory {
  const MihonBackupHistory({
    required this.url,
    required this.lastRead,
    this.readDuration = 0,
  });

  final String url;
  final int lastRead;
  final int readDuration;
}

/// One manga entry inside a Mihon / Tachiyomi backup, with its resolved folder names and progress.
class MihonBackupManga {
  const MihonBackupManga({
    required this.source,
    required this.url,
    required this.title,
    this.artist,
    this.author,
    this.description,
    this.genres = const [],
    this.status = 0,
    this.thumbnailUrl,
    this.dateAdded = 0,
    this.chapters = const [],
    this.categoryRefs = const [],
    this.folderNames = const [],
    this.favorite = true,
    this.history = const [],
  });

  final int source;
  final String url;
  final String title;
  final String? artist;
  final String? author;
  final String? description;
  final List<String> genres;
  final int status;
  final String? thumbnailUrl;
  final int dateAdded;
  final List<MihonBackupChapter> chapters;
  final List<int> categoryRefs;

  /// Folder names resolved against the backup's categories.
  final List<String> folderNames;
  final bool favorite;
  final List<MihonBackupHistory> history;

  /// Combined author / artist credit when both or either are given.
  String? get credit {
    final a = author?.trim() ?? '';
    final art = artist?.trim() ?? '';
    if (a.isEmpty && art.isEmpty) return null;
    if (a.isEmpty) return art;
    if (art.isEmpty || art.toLowerCase() == a.toLowerCase()) return a;
    return '$a, $art';
  }

  /// Deterministic VyseTV id for an imported series before (or alongside) matching a source.
  static String syntheticId(String title, {int source = 0, String url = ''}) {
    final clean = _normalizeTitle(title);
    final seed = clean.isNotEmpty ? clean : '$source:$url';
    var h = 0x811c9dc5;
    for (final b in utf8.encode(seed)) {
      h = ((h ^ b) * 0x01000193) & 0xFFFFFFFF;
    }
    final slug = clean.replaceAll(RegExp(r'[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
    final short = slug.length > 36 ? slug.substring(0, 36) : slug;
    return 'mihon:${short.isEmpty ? 'series' : short}-${h.toRadixString(16).padLeft(8, '0')}';
  }

  /// Converts this backup entry into a VyseTV [Manga] carrying all metadata from the backup.
  Manga toManga({String? existingId}) {
    final cover = thumbnailUrl != null && thumbnailUrl!.trim().startsWith('http') ? thumbnailUrl!.trim() : null;
    final id = existingId ?? syntheticId(title, source: source, url: url);
    // Detect type hint from genres when present (Manhwa / Manhua / Webtoon / Manga)
    String? type;
    for (final g in genres) {
      final low = g.trim().toLowerCase();
      if (low == 'manhwa' || low == 'webtoon') {
        type = 'Manhwa';
        break;
      } else if (low == 'manhua') {
        type = 'Manhua';
        break;
      } else if (low == 'manga') {
        type = 'Manga';
        break;
      }
    }
    return Manga(
      id: id,
      title: title.trim(),
      coverSmall: cover,
      coverNormal: cover,
      type: type ?? 'Manga',
      status: mihonStatusLabel(status),
      author: credit,
      tags: genres.where((g) => g.trim().isNotEmpty).map((g) => g.trim()).toSet().toList(),
      synopsis: description?.trim().isEmpty == true ? null : description?.trim(),
      url: url,
    );
  }

  /// Extracts reading progress from [chapters] and [history] so VyseTV's Continue Reading and
  /// chapter checkmarks pick up right where Mihon left off.
  MihonExtractedProgress? extractProgress() {
    if (chapters.isEmpty && history.isEmpty) return null;

    final readNumbers = <double>{};
    double? highestReadNumber;
    MihonBackupChapter? highestReadChapter;
    MihonBackupChapter? inProgressChapter;
    double? inProgressNumber;

    // History timestamps by chapter url -> ms epoch
    final historyByUrl = <String, int>{};
    var latestReadMs = 0;
    for (final h in history) {
      if (h.lastRead > (historyByUrl[h.url] ?? 0)) {
        historyByUrl[h.url] = h.lastRead;
      }
      if (h.lastRead > latestReadMs) latestReadMs = h.lastRead;
    }

    // Order chapters oldest-first by resolvedNumber, falling back to sourceOrder descending
    // (Mihon's sourceOrder 0 is typically the newest chapter in the list).
    final ordered = [...chapters];
    ordered.sort((a, b) {
      final na = a.resolvedNumber, nb = b.resolvedNumber;
      if (na != null && nb != null && na != nb) return na.compareTo(nb);
      return b.sourceOrder.compareTo(a.sourceOrder);
    });

    for (final c in ordered) {
      final num = c.resolvedNumber;
      if (c.read) {
        if (num != null) {
          readNumbers.add(num);
          if (highestReadNumber == null || num >= highestReadNumber) {
            highestReadNumber = num;
            highestReadChapter = c;
          }
        } else {
          highestReadChapter = c;
        }
        final fetched = c.lastModifiedAt > 0 ? c.lastModifiedAt : c.dateFetch;
        if (latestReadMs == 0 && fetched > latestReadMs) latestReadMs = fetched;
      } else if (c.lastPageRead > 0) {
        // Unfinished chapter with saved page progress — prefer the most recently read or highest one
        final tNew = historyByUrl[c.url] ?? 0;
        final tOld = inProgressChapter == null ? -1 : (historyByUrl[inProgressChapter.url] ?? 0);
        if (inProgressChapter == null ||
            tNew > tOld ||
            (tNew == tOld && num != null && (inProgressNumber == null || num > inProgressNumber))) {
          inProgressChapter = c;
          inProgressNumber = num;
        }
      }
    }

    if (readNumbers.isEmpty && highestReadChapter == null && inProgressChapter == null) {
      return null;
    }

    // Determine where "Continue reading" should open:
    // 1. If there is an unfinished chapter with lastPageRead > 0 (at or past highestReadNumber),
    //    resume that chapter at lastPageRead.
    // 2. Else if there is an unread chapter right after highestReadChapter in the backup's own
    //    chapter list, point to that next unread chapter at page 0.
    // 3. Else point to highestReadChapter (caught up).
    MihonBackupChapter target;
    int targetIndex;
    int targetPage;
    bool completedTarget = false;

    if (inProgressChapter != null &&
        (highestReadNumber == null || inProgressNumber == null || inProgressNumber >= highestReadNumber)) {
      target = inProgressChapter;
      targetIndex = ordered.indexOf(inProgressChapter);
      targetPage = math.max(0, inProgressChapter.lastPageRead);
    } else if (highestReadChapter != null) {
      final readIdx = ordered.lastIndexOf(highestReadChapter);
      MihonBackupChapter? nextUnread;
      var nextIdx = readIdx;
      for (var i = readIdx + 1; i < ordered.length; i++) {
        if (!ordered[i].read) {
          nextUnread = ordered[i];
          nextIdx = i;
          break;
        }
      }
      if (nextUnread != null) {
        target = nextUnread;
        targetIndex = nextIdx;
        targetPage = math.max(0, nextUnread.lastPageRead);
      } else {
        target = highestReadChapter;
        targetIndex = math.max(0, readIdx);
        targetPage = 0;
        completedTarget = true;
      }
    } else {
      return null;
    }

    final num = target.resolvedNumber;
    final label = num != null ? 'Chapter ${_shortNum(num)}' : (target.name.trim().isNotEmpty ? target.name.trim() : null);
    final sortedReads = readNumbers.toList()..sort();

    return MihonExtractedProgress(
      chapterIndex: math.max(0, targetIndex),
      pageIndex: targetPage,
      chapterLabel: label,
      chapterNumber: num,
      readUpTo: highestReadNumber,
      readNumbers: sortedReads,
      completedCurrent: completedTarget,
      lastReadMs: latestReadMs > 0 ? latestReadMs : (dateAdded > 0 ? dateAdded : DateTime.now().millisecondsSinceEpoch),
    );
  }
}

class MihonExtractedProgress {
  const MihonExtractedProgress({
    required this.chapterIndex,
    required this.pageIndex,
    this.chapterLabel,
    this.chapterNumber,
    this.readUpTo,
    this.readNumbers = const [],
    this.completedCurrent = false,
    required this.lastReadMs,
  });

  final int chapterIndex;
  final int pageIndex;
  final String? chapterLabel;
  final double? chapterNumber;
  final double? readUpTo;
  final List<double> readNumbers;
  final bool completedCurrent;
  final int lastReadMs;
}

/// Parsed contents of a Mihon / Tachiyomi backup archive.
class MihonBackup {
  const MihonBackup({
    required this.categories,
    required this.manga,
    this.sources = const {},
  });

  final List<MihonBackupCategory> categories;
  final List<MihonBackupManga> manga;
  final Map<int, String> sources;

  /// Series marked as in the user's library (`favorite == true`).
  List<MihonBackupManga> get libraryManga => [for (final m in manga) if (m.favorite) m];

  /// Series with any read chapters or in-progress page state.
  int get withProgressCount => manga.where((m) => m.extractProgress() != null).length;

  /// Decodes a `.tachibk`, `.proto.gz`, `.proto`, `.json.gz`, or `.json` byte buffer.
  static MihonBackup decode(Uint8List rawBytes) {
    if (rawBytes.isEmpty) throw const FormatException('Backup file is empty.');

    Uint8List payload = rawBytes;
    if (rawBytes.length >= 2 && rawBytes[0] == 0x1F && rawBytes[1] == 0x8B) {
      try {
        payload = Uint8List.fromList(gzip.decode(rawBytes));
      } catch (e) {
        throw FormatException('Backup archive could not be decompressed: $e');
      }
    }
    if (payload.isEmpty) throw const FormatException('Backup archive contains no data.');

    // Check whether payload is JSON (starts with optional UTF-8 BOM + whitespace + '{')
    var first = 0;
    if (payload.length >= 3 && payload[0] == 0xEF && payload[1] == 0xBB && payload[2] == 0xBF) {
      first = 3;
    }
    while (first < payload.length &&
        (payload[first] == 0x20 || payload[first] == 0x09 || payload[first] == 0x0A || payload[first] == 0x0D)) {
      first++;
    }
    if (first < payload.length && payload[first] == 0x7B /* '{' */) {
      return _decodeJson(utf8.decode(payload, allowMalformed: true));
    }

    return _decodeProto(payload);
  }

  /// Encodes [categories] and [manga] into a Mihon-compatible `.tachibk` (gzipped protobuf) byte
  /// array. Setting `gzipped: false` returns the raw protobuf bytes (useful for inspection/tests).
  static Uint8List encode({
    required List<MihonBackupCategory> categories,
    required List<MihonBackupManga> manga,
    Map<int, String> sources = const {},
    bool gzipped = true,
  }) {
    final out = _ProtoWriter();
    for (final m in manga) {
      out.writeMessage(1, _encodeManga(m));
    }
    for (final c in categories) {
      out.writeMessage(2, _encodeCategory(c));
    }
    for (final e in sources.entries) {
      final s = _ProtoWriter()
        ..writeString(1, e.value)
        ..writeVarintField(2, e.key);
      out.writeMessage(101, s.toBytes());
    }
    final proto = out.toBytes();
    return gzipped ? Uint8List.fromList(gzip.encode(proto)) : proto;
  }

  // ───────── Protobuf Decoder ─────────

  static MihonBackup _decodeProto(Uint8List bytes) {
    final r = _ProtoReader(bytes);
    final rawCategories = <MihonBackupCategory>[];
    final rawManga = <MihonBackupManga>[];
    final sources = <int, String>{};

    while (!r.isAtEnd) {
      final (field, wire) = r.readTag();
      if (field == 0) break;
      switch ((field, wire)) {
        case (1, 2):
          rawManga.add(_readManga(r.readBytes()));
        case (2, 2):
          rawCategories.add(_readCategory(r.readBytes()));
        case (101, 2):
          final s = _readSource(r.readBytes());
          if (s != null) sources[s.$1] = s.$2;
        default:
          r.skip(wire);
      }
    }

    if (rawManga.isEmpty && rawCategories.isEmpty && sources.isEmpty && bytes.isNotEmpty) {
      throw const FormatException('Not a valid Mihon or Tachiyomi backup file.');
    }

    // Sort categories by order, keeping original order for ties.
    final indexedCats = [for (final (i, c) in rawCategories.indexed) (i, c)]
      ..sort((a, b) => a.$2.order != b.$2.order ? a.$2.order.compareTo(b.$2.order) : a.$1 - b.$1);
    final categories = [for (final x in indexedCats) x.$2];

    // Resolve category references on each manga:
    // - Mihon 0.16.4+ sets BackupCategory.id (@ProtoNumber(3)) >= 0 and puts category ids in
    //   BackupManga.categories.
    // - Older Tachiyomi leaves id unset and puts BackupCategory.order (or 0-based index) in
    //   BackupManga.categories.
    final useExplicitIds = categories.any((c) => c.id != null && c.id! >= 0);
    final byId = <int, String>{
      for (final c in categories)
        if (c.id != null && c.id! >= 0 && c.name.trim().isNotEmpty) c.id!: c.name.trim(),
    };
    final byOrder = <int, String>{
      for (final c in categories)
        if (c.name.trim().isNotEmpty) c.order: c.name.trim(),
    };

    String? resolveCat(int ref) {
      if (useExplicitIds && byId.containsKey(ref)) return byId[ref];
      if (byOrder.containsKey(ref)) return byOrder[ref];
      if (byId.containsKey(ref)) return byId[ref];
      if (ref >= 0 && ref < rawCategories.length) {
        final n = rawCategories[ref].name.trim();
        if (n.isNotEmpty) return n;
      }
      return null;
    }

    final resolvedManga = [
      for (final m in rawManga)
        if (m.title.trim().isNotEmpty)
          MihonBackupManga(
            source: m.source,
            url: m.url,
            title: m.title.trim(),
            artist: m.artist,
            author: m.author,
            description: m.description,
            genres: m.genres,
            status: m.status,
            thumbnailUrl: m.thumbnailUrl,
            dateAdded: m.dateAdded,
            chapters: m.chapters,
            categoryRefs: m.categoryRefs,
            folderNames: _uniqueStrings([for (final ref in m.categoryRefs) ?resolveCat(ref)]),
            favorite: m.favorite,
            history: m.history,
          ),
    ];

    final cleanCategories = <MihonBackupCategory>[];
    final seenCatNames = <String>{};
    for (final c in categories) {
      final name = c.name.trim();
      if (name.isEmpty || !seenCatNames.add(name.toLowerCase())) continue;
      cleanCategories.add(MihonBackupCategory(name: name, order: c.order, id: c.id, flags: c.flags));
    }

    return MihonBackup(categories: cleanCategories, manga: resolvedManga, sources: sources);
  }

  static MihonBackupCategory _readCategory(Uint8List bytes) {
    final r = _ProtoReader(bytes);
    var name = '';
    var order = 0;
    int? id;
    var flags = 0;
    while (!r.isAtEnd) {
      final (field, wire) = r.readTag();
      switch ((field, wire)) {
        case (1, 2):
          name = r.readString();
        case (2, 0):
          order = r.readVarint();
        case (3, 0):
          final v = r.readVarint();
          if (v >= 0) id = v;
        case (100, 0):
          flags = r.readVarint();
        default:
          r.skip(wire);
      }
    }
    return MihonBackupCategory(name: name, order: order, id: id, flags: flags);
  }

  static (int, String)? _readSource(Uint8List bytes) {
    final r = _ProtoReader(bytes);
    var name = '';
    int? id;
    while (!r.isAtEnd) {
      final (field, wire) = r.readTag();
      switch ((field, wire)) {
        case (1, 2):
          name = r.readString();
        case (2, 0):
          id = r.readVarint();
        default:
          r.skip(wire);
      }
    }
    return id != null && name.isNotEmpty ? (id, name) : null;
  }

  static MihonBackupManga _readManga(Uint8List bytes) {
    final r = _ProtoReader(bytes);
    var source = 0;
    var url = '';
    var title = '';
    String? artist;
    String? author;
    String? description;
    final genres = <String>[];
    var status = 0;
    String? thumbnailUrl;
    var dateAdded = 0;
    final chapters = <MihonBackupChapter>[];
    final categories = <int>[];
    // Note: kotlinx.serialization omits `favorite` when true (its default in BackupManga.kt)!
    var favorite = true;
    final history = <MihonBackupHistory>[];

    while (!r.isAtEnd) {
      final (field, wire) = r.readTag();
      switch ((field, wire)) {
        case (1, 0):
          source = r.readVarint();
        case (2, 2):
          url = r.readString();
        case (3, 2):
          title = r.readString();
        case (4, 2):
          artist = r.readString();
        case (5, 2):
          author = r.readString();
        case (6, 2):
          description = r.readString();
        case (7, 2):
          genres.add(r.readString());
        case (8, 0):
          status = r.readVarint();
        case (9, 2):
          thumbnailUrl = r.readString();
        case (13, 0):
          dateAdded = r.readVarint();
        case (16, 2):
          chapters.add(_readChapter(r.readBytes()));
        case (17, 0):
          categories.add(r.readVarint());
        case (17, 2):
          // Packed repeated int64
          final sub = _ProtoReader(r.readBytes());
          while (!sub.isAtEnd) {
            categories.add(sub.readVarint());
          }
        case (100, 0):
          favorite = r.readVarint() != 0;
        case (101, 2):
          final h = _readHistory(r.readBytes());
          if (h != null) history.add(h);
        case (102, 2):
          // Legacy BrokenBackupHistory fallback when tag 102 is a message
          final h = _readHistory(r.readBytes());
          if (h != null) history.add(h);
        default:
          r.skip(wire);
      }
    }

    return MihonBackupManga(
      source: source,
      url: url,
      title: title,
      artist: artist,
      author: author,
      description: description,
      genres: genres,
      status: status,
      thumbnailUrl: thumbnailUrl,
      dateAdded: dateAdded,
      chapters: chapters,
      categoryRefs: categories,
      favorite: favorite,
      history: history,
    );
  }

  static MihonBackupChapter _readChapter(Uint8List bytes) {
    final r = _ProtoReader(bytes);
    var url = '';
    var name = '';
    String? scanlator;
    var read = false;
    var bookmark = false;
    var lastPageRead = 0;
    var dateFetch = 0;
    var dateUpload = 0;
    double? chapterNumber;
    var sourceOrder = 0;
    var lastModifiedAt = 0;

    while (!r.isAtEnd) {
      final (field, wire) = r.readTag();
      switch ((field, wire)) {
        case (1, 2):
          url = r.readString();
        case (2, 2):
          name = r.readString();
        case (3, 2):
          scanlator = r.readString();
        case (4, 0):
          read = r.readVarint() != 0;
        case (5, 0):
          bookmark = r.readVarint() != 0;
        case (6, 0):
          lastPageRead = r.readVarint();
        case (7, 0):
          dateFetch = r.readVarint();
        case (8, 0):
          dateUpload = r.readVarint();
        case (9, 5):
          final f = r.readFloat32();
          if (f.isFinite && f >= 0) chapterNumber = _cleanFloat(f);
        case (9, 1):
          final d = r.readFloat64();
          if (d.isFinite && d >= 0) chapterNumber = _cleanFloat(d);
        case (9, 0):
          final v = r.readVarint();
          if (v >= 0) chapterNumber = v.toDouble();
        case (10, 0):
          sourceOrder = r.readVarint();
        case (11, 0):
          lastModifiedAt = r.readVarint();
        default:
          r.skip(wire);
      }
    }

    return MihonBackupChapter(
      url: url,
      name: name,
      scanlator: scanlator,
      read: read,
      bookmark: bookmark,
      lastPageRead: lastPageRead,
      dateFetch: dateFetch,
      dateUpload: dateUpload,
      chapterNumber: chapterNumber,
      sourceOrder: sourceOrder,
      lastModifiedAt: lastModifiedAt,
    );
  }

  static MihonBackupHistory? _readHistory(Uint8List bytes) {
    final r = _ProtoReader(bytes);
    var url = '';
    var lastRead = 0;
    var readDuration = 0;
    while (!r.isAtEnd) {
      final (field, wire) = r.readTag();
      switch ((field, wire)) {
        case (0, 2):
        case (1, 2):
          url = r.readString();
        case (1, 0):
        case (2, 0):
          lastRead = r.readVarint();
        case (3, 0):
          readDuration = r.readVarint();
        default:
          r.skip(wire);
      }
    }
    return url.isEmpty && lastRead <= 0
        ? null
        : MihonBackupHistory(url: url, lastRead: lastRead, readDuration: readDuration);
  }

  // ───────── Protobuf Encoder ─────────

  static Uint8List _encodeCategory(MihonBackupCategory c) {
    final w = _ProtoWriter()
      ..writeString(1, c.name)
      ..writeVarintField(2, c.order);
    if (c.id != null && c.id! >= 0) w.writeVarintField(3, c.id!);
    if (c.flags != 0) w.writeVarintField(100, c.flags);
    return w.toBytes();
  }

  static Uint8List _encodeManga(MihonBackupManga m) {
    final w = _ProtoWriter()
      ..writeVarintField(1, m.source)
      ..writeString(2, m.url)
      ..writeString(3, m.title);
    if (m.artist != null && m.artist!.isNotEmpty) w.writeString(4, m.artist!);
    if (m.author != null && m.author!.isNotEmpty) w.writeString(5, m.author!);
    if (m.description != null && m.description!.isNotEmpty) w.writeString(6, m.description!);
    for (final g in m.genres) {
      if (g.isNotEmpty) w.writeString(7, g);
    }
    if (m.status != 0) w.writeVarintField(8, m.status);
    if (m.thumbnailUrl != null && m.thumbnailUrl!.isNotEmpty) w.writeString(9, m.thumbnailUrl!);
    if (m.dateAdded > 0) w.writeVarintField(13, m.dateAdded);
    for (final c in m.chapters) {
      w.writeMessage(16, _encodeChapter(c));
    }
    for (final cat in m.categoryRefs) {
      w.writeVarintField(17, cat);
    }
    w.writeVarintField(100, m.favorite ? 1 : 0);
    for (final h in m.history) {
      final hw = _ProtoWriter()
        ..writeString(1, h.url)
        ..writeVarintField(2, h.lastRead);
      if (h.readDuration > 0) hw.writeVarintField(3, h.readDuration);
      w.writeMessage(101, hw.toBytes());
    }
    return w.toBytes();
  }

  static Uint8List _encodeChapter(MihonBackupChapter c) {
    final w = _ProtoWriter()
      ..writeString(1, c.url)
      ..writeString(2, c.name);
    if (c.scanlator != null && c.scanlator!.isNotEmpty) w.writeString(3, c.scanlator!);
    if (c.read) w.writeVarintField(4, 1);
    if (c.bookmark) w.writeVarintField(5, 1);
    if (c.lastPageRead > 0) w.writeVarintField(6, c.lastPageRead);
    if (c.dateFetch > 0) w.writeVarintField(7, c.dateFetch);
    if (c.dateUpload > 0) w.writeVarintField(8, c.dateUpload);
    w.writeFloat32Field(9, c.chapterNumber ?? -1.0);
    if (c.sourceOrder != 0) w.writeVarintField(10, c.sourceOrder);
    if (c.lastModifiedAt > 0) w.writeVarintField(11, c.lastModifiedAt);
    return w.toBytes();
  }

  // ───────── Legacy / Modern JSON Decoder ─────────

  static MihonBackup _decodeJson(String text) {
    final Object? root;
    try {
      root = json.decode(text);
    } catch (e) {
      throw FormatException('Invalid JSON backup: $e');
    }
    if (root is! Map) throw const FormatException('JSON backup root must be an object.');

    // 1. Modern JSON representation: {"backupManga": [...], "backupCategories": [...]}
    if (root['backupManga'] is List || root['backupCategories'] is List) {
      return _decodeModernJson(Map<String, dynamic>.from(root));
    }

    // 2. Legacy Tachiyomi v2 JSON: {"version": 2, "mangas": [...], "categories": [...]}
    if (root['mangas'] is List || root['categories'] is List) {
      return _decodeLegacyV2Json(Map<String, dynamic>.from(root));
    }

    throw const FormatException('Unrecognised JSON manga backup format.');
  }

  static MihonBackup _decodeModernJson(Map<String, dynamic> root) {
    final rawCats = (root['backupCategories'] as List?) ?? const [];
    final categories = <MihonBackupCategory>[];
    for (final (i, c) in rawCats.indexed) {
      if (c is! Map) continue;
      final name = '${c['name'] ?? ''}'.trim();
      if (name.isEmpty) continue;
      final order = _asInt(c['order']) ?? i;
      final id = _asInt(c['id']);
      categories.add(MihonBackupCategory(name: name, order: order, id: id != null && id >= 0 ? id : null));
    }
    categories.sort((a, b) => a.order.compareTo(b.order));

    final useExplicitIds = categories.any((c) => c.id != null && c.id! >= 0);
    final byId = {for (final c in categories) if (c.id != null) c.id!: c.name};
    final byOrder = {for (final c in categories) c.order: c.name};

    final mangaList = <MihonBackupManga>[];
    for (final item in (root['backupManga'] as List?) ?? const []) {
      if (item is! Map) continue;
      final m = Map<String, dynamic>.from(item);
      final title = '${m['title'] ?? ''}'.trim();
      if (title.isEmpty) continue;

      final folderNames = <String>[];
      final catRefs = <int>[];
      for (final rawRef in (m['categories'] as List?) ?? const []) {
        if (rawRef is String && rawRef.trim().isNotEmpty) {
          folderNames.add(rawRef.trim());
        } else if (_asInt(rawRef) case final ref?) {
          catRefs.add(ref);
          final name = (useExplicitIds ? byId[ref] : null) ?? byOrder[ref] ?? byId[ref];
          if (name != null) folderNames.add(name);
        }
      }

      final chapters = <MihonBackupChapter>[];
      for (final (ci, ch) in ((m['chapters'] as List?) ?? const []).indexed) {
        if (ch is! Map) continue;
        final numVal = (ch['chapterNumber'] as num?)?.toDouble();
        chapters.add(MihonBackupChapter(
          url: '${ch['url'] ?? ''}',
          name: '${ch['name'] ?? ''}',
          scanlator: ch['scanlator'] as String?,
          read: ch['read'] == true || ch['read'] == 1,
          bookmark: ch['bookmark'] == true || ch['bookmark'] == 1,
          lastPageRead: _asInt(ch['lastPageRead']) ?? 0,
          dateFetch: _asInt(ch['dateFetch']) ?? 0,
          dateUpload: _asInt(ch['dateUpload']) ?? 0,
          chapterNumber: numVal != null && numVal >= 0 ? _cleanFloat(numVal) : null,
          sourceOrder: _asInt(ch['sourceOrder']) ?? ci,
        ));
      }

      final history = <MihonBackupHistory>[];
      for (final h in (m['history'] as List?) ?? const []) {
        if (h is Map) {
          final lr = _asInt(h['lastRead']) ?? 0;
          if (lr > 0) history.add(MihonBackupHistory(url: '${h['url'] ?? ''}', lastRead: lr));
        }
      }

      mangaList.add(MihonBackupManga(
        source: _asInt(m['source']) ?? 0,
        url: '${m['url'] ?? ''}',
        title: title,
        artist: m['artist'] as String?,
        author: m['author'] as String?,
        description: m['description'] as String?,
        genres: [for (final g in (m['genre'] as List?) ?? (m['genres'] as List?) ?? const []) '$g'],
        status: _asInt(m['status']) ?? 0,
        thumbnailUrl: m['thumbnailUrl'] as String?,
        dateAdded: _asInt(m['dateAdded']) ?? 0,
        chapters: chapters,
        categoryRefs: catRefs,
        folderNames: _uniqueStrings(folderNames),
        favorite: m['favorite'] == null ? true : (m['favorite'] == true || m['favorite'] == 1),
        history: history,
      ));
    }

    return MihonBackup(categories: categories, manga: mangaList);
  }

  static MihonBackup _decodeLegacyV2Json(Map<String, dynamic> root) {
    final categories = <MihonBackupCategory>[];
    for (final (i, c) in ((root['categories'] as List?) ?? const []).indexed) {
      if (c is List && c.isNotEmpty) {
        final name = '${c[0]}'.trim();
        final order = c.length > 1 ? (_asInt(c[1]) ?? i) : i;
        if (name.isNotEmpty) categories.add(MihonBackupCategory(name: name, order: order));
      } else if (c is Map && '${c['name'] ?? ''}'.trim().isNotEmpty) {
        categories.add(MihonBackupCategory(name: '${c['name']}'.trim(), order: _asInt(c['order']) ?? i));
      }
    }
    categories.sort((a, b) => a.order.compareTo(b.order));
    final seenCatNames = {for (final c in categories) c.name.toLowerCase()};

    final mangaList = <MihonBackupManga>[];
    for (final entry in (root['mangas'] as List?) ?? const []) {
      if (entry is! Map) continue;
      var url = '';
      var title = '';
      var source = 0;
      String? thumb;
      String? author;
      String? artist;
      String? desc;
      var status = 0;
      final genres = <String>[];

      final head = entry['manga'];
      if (head is List && head.length >= 2) {
        url = '${head[0]}';
        title = '${head[1]}'.trim();
        if (head.length > 2) source = _asInt(head[2]) ?? 0;
      } else if (head is Map) {
        url = '${head['url'] ?? ''}';
        title = '${head['title'] ?? ''}'.trim();
        source = _asInt(head['source']) ?? 0;
        thumb = head['thumbnailUrl'] as String?;
        author = head['author'] as String?;
        artist = head['artist'] as String?;
        desc = head['description'] as String?;
        status = _asInt(head['status']) ?? 0;
        for (final g in (head['genre'] as List?) ?? const []) {
          genres.add('$g');
        }
      }
      if (title.isEmpty) continue;

      final folders = <String>[];
      for (final c in (entry['categories'] as List?) ?? const []) {
        final n = '$c'.trim();
        if (n.isEmpty) continue;
        folders.add(n);
        if (seenCatNames.add(n.toLowerCase())) {
          categories.add(MihonBackupCategory(name: n, order: categories.length));
        }
      }

      final chapters = <MihonBackupChapter>[];
      for (final (ci, ch) in ((entry['chapters'] as List?) ?? const []).indexed) {
        if (ch is! Map) continue;
        final chUrl = '${ch['u'] ?? ch['url'] ?? ''}';
        final chName = '${ch['n'] ?? ch['name'] ?? ''}'.trim();
        final numVal = (ch['cn'] ?? ch['chapterNumber'] as Object?);
        final dNum = numVal is num ? numVal.toDouble() : double.tryParse('$numVal');
        chapters.add(MihonBackupChapter(
          url: chUrl,
          name: chName.isNotEmpty ? chName : chUrl,
          read: ch['r'] == 1 || ch['r'] == true || ch['read'] == true,
          bookmark: ch['b'] == 1 || ch['b'] == true || ch['bookmark'] == true,
          lastPageRead: _asInt(ch['l'] ?? ch['lastPageRead']) ?? 0,
          chapterNumber: dNum != null && dNum >= 0 ? _cleanFloat(dNum) : null,
          sourceOrder: ci,
        ));
      }

      final history = <MihonBackupHistory>[];
      for (final h in (entry['history'] as List?) ?? const []) {
        if (h is List && h.length >= 2) {
          final lr = _asInt(h[1]) ?? 0;
          if (lr > 0) history.add(MihonBackupHistory(url: '${h[0]}', lastRead: lr));
        } else if (h is Map) {
          final lr = _asInt(h['lastRead']) ?? 0;
          if (lr > 0) history.add(MihonBackupHistory(url: '${h['url'] ?? ''}', lastRead: lr));
        }
      }

      mangaList.add(MihonBackupManga(
        source: source,
        url: url,
        title: title,
        author: author,
        artist: artist,
        description: desc,
        genres: genres,
        status: status,
        thumbnailUrl: thumb,
        chapters: chapters,
        folderNames: _uniqueStrings(folders),
        favorite: true,
        history: history,
      ));
    }

    return MihonBackup(categories: categories, manga: mangaList);
  }
}

// ───────── Minimal Protobuf Wire Reader & Writer ─────────

class _ProtoReader {
  _ProtoReader(this._buf) : _bd = ByteData.sublistView(_buf);

  final Uint8List _buf;
  final ByteData _bd;
  int _pos = 0;

  bool get isAtEnd => _pos >= _buf.length;

  (int, int) readTag() {
    if (isAtEnd) return (0, 0);
    final tag = readVarint();
    final field = tag >>> 3;
    final wire = tag & 0x7;
    if (field == 0) throw const FormatException('Invalid protobuf field tag 0.');
    return (field, wire);
  }

  int readVarint() {
    var result = 0;
    var shift = 0;
    while (_pos < _buf.length) {
      final b = _buf[_pos++];
      result |= (b & 0x7F) << shift;
      if ((b & 0x80) == 0) return result;
      shift += 7;
      if (shift > 63) throw const FormatException('Malformed protobuf varint.');
    }
    throw const FormatException('Truncated protobuf varint.');
  }

  Uint8List readBytes() {
    final len = readVarint();
    if (len < 0 || _pos + len > _buf.length) {
      throw const FormatException('Truncated length-delimited protobuf field.');
    }
    final sub = Uint8List.sublistView(_buf, _pos, _pos + len);
    _pos += len;
    return sub;
  }

  String readString() => utf8.decode(readBytes(), allowMalformed: true);

  double readFloat32() {
    if (_pos + 4 > _buf.length) throw const FormatException('Truncated protobuf fixed32.');
    final v = _bd.getFloat32(_pos, Endian.little);
    _pos += 4;
    return v;
  }

  double readFloat64() {
    if (_pos + 8 > _buf.length) throw const FormatException('Truncated protobuf fixed64.');
    final v = _bd.getFloat64(_pos, Endian.little);
    _pos += 8;
    return v;
  }

  void skip(int wire) {
    switch (wire) {
      case 0:
        readVarint();
      case 1:
        if (_pos + 8 > _buf.length) throw const FormatException('Truncated fixed64 skip.');
        _pos += 8;
      case 2:
        final len = readVarint();
        if (len < 0 || _pos + len > _buf.length) throw const FormatException('Truncated bytes skip.');
        _pos += len;
      case 3:
        // Start group: skip until matching end group (wire 4)
        while (!isAtEnd) {
          final (_, w) = readTag();
          if (w == 4) break;
          skip(w);
        }
      case 4:
        break;
      case 5:
        if (_pos + 4 > _buf.length) throw const FormatException('Truncated fixed32 skip.');
        _pos += 4;
      default:
        throw FormatException('Unknown protobuf wire type: $wire');
    }
  }
}

class _ProtoWriter {
  final _out = BytesBuilder(copy: false);

  void _writeVarint(int value) {
    var v = value;
    // Write unsigned 64-bit representation in 7-bit chunks
    while ((v & ~0x7F) != 0) {
      _out.addByte((v & 0x7F) | 0x80);
      v = v >>> 7;
    }
    _out.addByte(v & 0x7F);
  }

  void _writeTag(int field, int wire) => _writeVarint((field << 3) | wire);

  void writeVarintField(int field, int value) {
    _writeTag(field, 0);
    _writeVarint(value);
  }

  void writeFloat32Field(int field, double value) {
    _writeTag(field, 5);
    final b = Uint8List(4);
    ByteData.sublistView(b).setFloat32(0, value, Endian.little);
    _out.add(b);
  }

  void writeBytesField(int field, Uint8List bytes) {
    _writeTag(field, 2);
    _writeVarint(bytes.length);
    _out.add(bytes);
  }

  void writeString(int field, String value) {
    final encoded = utf8.encode(value);
    writeBytesField(field, encoded);
  }

  void writeMessage(int field, Uint8List messageBytes) => writeBytesField(field, messageBytes);

  Uint8List toBytes() => _out.takeBytes();
}

// ───────── Helpers ─────────

double _cleanFloat(double v) => (v * 10000).roundToDouble() / 10000;

String _shortNum(double n) => n == n.roundToDouble() ? n.toInt().toString() : n.toString();

int? _asInt(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v);
  return null;
}

List<String> _uniqueStrings(Iterable<String> items) {
  final seen = <String>{};
  final out = <String>[];
  for (final s in items) {
    final t = s.trim();
    if (t.isNotEmpty && seen.add(t.toLowerCase())) out.add(t);
  }
  return out;
}

String _normalizeTitle(String s) => s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

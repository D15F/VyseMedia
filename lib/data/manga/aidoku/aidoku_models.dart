import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'postcard.dart';

/// Aidoku listing descriptor (`aidoku::Listing`).
class AidokuListing {
  final String id;
  final String name;
  final int kind; // 0 = Default, 1 = List

  const AidokuListing({
    required this.id,
    required this.name,
    this.kind = 0,
  });

  void encode(PostcardWriter w) {
    w.writeString(id);
    w.writeString(name);
    w.writeVarUint(kind);
  }

  factory AidokuListing.decode(PostcardReader r) => AidokuListing(
        id: r.readString(),
        name: r.readString(),
        kind: r.readVarUint(),
      );

  factory AidokuListing.fromJson(Map<String, dynamic> j) => AidokuListing(
        id: (j['id'] ?? '').toString(),
        name: (j['name'] ?? j['id'] ?? '').toString(),
        kind: j['kind'] is int ? j['kind'] as int : 0,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'kind': kind,
      };
}

/// Aidoku chapter model (`aidoku::Chapter`).
class AidokuChapter {
  final String key;
  final String? title;
  final double? chapterNumber;
  final double? volumeNumber;
  final int? dateUploaded; // Unix seconds
  final List<String>? scanlators;
  final String? url;
  final String? language;
  final String? thumbnail;
  final bool locked;

  const AidokuChapter({
    required this.key,
    this.title,
    this.chapterNumber,
    this.volumeNumber,
    this.dateUploaded,
    this.scanlators,
    this.url,
    this.language,
    this.thumbnail,
    this.locked = false,
  });

  void encode(PostcardWriter w) {
    w.writeString(key);
    w.writeOption(title, w.writeString);
    w.writeOption(chapterNumber, w.writeF32);
    w.writeOption(volumeNumber, w.writeF32);
    w.writeOption(dateUploaded, w.writeVarInt64);
    w.writeOption(scanlators, (list) => w.writeList(list, w.writeString));
    w.writeOption(url, w.writeString);
    w.writeOption(language, w.writeString);
    w.writeOption(thumbnail, w.writeString);
    w.writeBool(locked);
  }

  factory AidokuChapter.decode(PostcardReader r) => AidokuChapter(
        key: r.readString(),
        title: r.readOption(r.readString),
        chapterNumber: r.readOption(r.readF32),
        volumeNumber: r.readOption(r.readF32),
        dateUploaded: r.readOption(r.readVarInt64),
        scanlators: r.readOption(() => r.readList(r.readString)),
        url: r.readOption(r.readString),
        language: r.readOption(r.readString),
        thumbnail: r.readOption(r.readString),
        locked: r.readBool(),
      );

  String displayName() {
    final buf = StringBuffer();
    if (volumeNumber != null && volumeNumber! > 0) {
      final v = volumeNumber!;
      buf.write('Vol. ${v == v.truncateToDouble() ? v.toInt() : v} ');
    }
    if (chapterNumber != null) {
      final c = chapterNumber!;
      final numStr = c == c.truncateToDouble() ? '${c.toInt()}' : '$c';
      buf.write('Ch. $numStr');
      if (title != null && title!.trim().isNotEmpty) {
        buf.write(' - ${title!.trim()}');
      }
      return buf.toString();
    }
    if (title != null && title!.trim().isNotEmpty) {
      buf.write(title!.trim());
      return buf.toString();
    }
    return key;
  }
}

/// Aidoku manga model (`aidoku::Manga`).
class AidokuManga {
  final String key;
  final String title;
  final String? cover;
  final List<String>? artists;
  final List<String>? authors;
  final String? description;
  final String? url;
  final List<String>? tags;
  final int status; // 0=Unknown,1=Ongoing,2=Completed,3=Cancelled,4=Hiatus
  final int contentRating; // 0=Unknown,1=Safe,2=Suggestive,3=NSFW
  final int viewer; // 0=Unknown,1=LTR,2=RTL,3=Vertical,4=Webtoon
  final int updateStrategy; // 0=Always,1=Never
  final int? nextUpdateTime;
  final List<AidokuChapter>? chapters;

  const AidokuManga({
    required this.key,
    required this.title,
    this.cover,
    this.artists,
    this.authors,
    this.description,
    this.url,
    this.tags,
    this.status = 0,
    this.contentRating = 0,
    this.viewer = 0,
    this.updateStrategy = 0,
    this.nextUpdateTime,
    this.chapters,
  });

  void encode(PostcardWriter w) {
    w.writeString(key);
    w.writeString(title);
    w.writeOption(cover, w.writeString);
    w.writeOption(artists, (l) => w.writeList(l, w.writeString));
    w.writeOption(authors, (l) => w.writeList(l, w.writeString));
    w.writeOption(description, w.writeString);
    w.writeOption(url, w.writeString);
    w.writeOption(tags, (l) => w.writeList(l, w.writeString));
    w.writeVarUint(status);
    w.writeVarUint(contentRating);
    w.writeVarUint(viewer);
    w.writeVarUint(updateStrategy);
    w.writeOption(nextUpdateTime, w.writeVarInt64);
    w.writeOption(chapters, (l) => w.writeList(l, (c) => c.encode(w)));
  }

  factory AidokuManga.decode(PostcardReader r) => AidokuManga(
        key: r.readString(),
        title: r.readString(),
        cover: r.readOption(r.readString),
        artists: r.readOption(() => r.readList(r.readString)),
        authors: r.readOption(() => r.readList(r.readString)),
        description: r.readOption(r.readString),
        url: r.readOption(r.readString),
        tags: r.readOption(() => r.readList(r.readString)),
        status: r.readVarUint(),
        contentRating: r.readVarUint(),
        viewer: r.readVarUint(),
        updateStrategy: r.readVarUint(),
        nextUpdateTime: r.readOption(r.readVarInt64),
        chapters: r.readOption(() => r.readList(() => AidokuChapter.decode(r))),
      );

  String statusLabel() => switch (status) {
        1 => 'Ongoing',
        2 => 'Completed',
        3 => 'Cancelled',
        4 => 'Hiatus',
        _ => '',
      };
}

/// Page of manga results (`aidoku::MangaPageResult`).
class AidokuMangaPageResult {
  final List<AidokuManga> entries;
  final bool hasNextPage;

  const AidokuMangaPageResult({
    required this.entries,
    required this.hasNextPage,
  });

  factory AidokuMangaPageResult.decode(PostcardReader r) =>
      AidokuMangaPageResult(
        entries: r.readList(() => AidokuManga.decode(r)),
        hasNextPage: r.readBool(),
      );
}

/// Decoded page (`aidoku::Page`).
class AidokuPage {
  final String? url;
  final Map<String, String>? context;
  final String? text;
  final String? thumbnail;

  const AidokuPage({
    this.url,
    this.context,
    this.text,
    this.thumbnail,
  });

  factory AidokuPage.decode(PostcardReader r) {
    final variant = r.readVarUint();
    String? url;
    Map<String, String>? context;
    String? text;
    switch (variant) {
      case 0: // PageContent::Url(String, Option<PageContext>)
        url = r.readString();
        context = r.readOption(r.readStringMap);
      case 1: // PageContent::Text(String)
        text = r.readString();
      case 2: // PageContent::Image(ImageRef -> i32 rid)
        r.readVarInt32();
      case 3: // PageContent::Zip(String, String)
        url = r.readString();
        r.readString();
    }
    final thumbnail = r.readOption(r.readString);
    r.readBool(); // has_description
    r.readOption(r.readString); // description
    return AidokuPage(
      url: url,
      context: context,
      text: text,
      thumbnail: thumbnail,
    );
  }
}

/// Entry from an Aidoku repository `index.min.json`.
class AidokuRepoEntry {
  final String id;
  final String name;
  final int version;
  final String? iconUrl;
  final String downloadUrl;
  final List<String> languages;
  final int contentRating; // 0=Safe, 1=Suggestive, 2=NSFW
  final String? baseUrl;
  final String? minAppVersion;
  final String repoUrl;

  const AidokuRepoEntry({
    required this.id,
    required this.name,
    required this.version,
    required this.iconUrl,
    required this.downloadUrl,
    required this.languages,
    required this.contentRating,
    required this.baseUrl,
    required this.minAppVersion,
    required this.repoUrl,
  });

  bool get isNsfw => contentRating >= 2;

  static String _resolve(String baseRepoUrl, String relative) {
    if (relative.startsWith('http://') || relative.startsWith('https://')) {
      return relative;
    }
    final base = Uri.tryParse(baseRepoUrl);
    if (base == null) return relative;
    return base.resolve(relative).toString();
  }

  factory AidokuRepoEntry.fromJson(
    Map<String, dynamic> j, {
    required String repoUrl,
  }) {
    final rawIcon = (j['iconURL'] ?? j['icon'] ?? '').toString().trim();
    final rawDl = (j['downloadURL'] ?? j['file'] ?? '').toString().trim();
    final langs = <String>[];
    if (j['languages'] is List) {
      for (final l in j['languages'] as List) {
        final s = l.toString().trim();
        if (s.isNotEmpty) langs.add(s);
      }
    } else if (j['lang'] != null && j['lang'].toString().isNotEmpty) {
      langs.add(j['lang'].toString());
    }
    final rawBase = (j['baseURL'] ?? j['url'] ?? '').toString().trim();
    return AidokuRepoEntry(
      id: (j['id'] ?? '').toString().trim(),
      name: (j['name'] ?? j['id'] ?? '').toString().trim(),
      version: j['version'] is int
          ? j['version'] as int
          : int.tryParse('${j['version']}') ?? 1,
      iconUrl: rawIcon.isEmpty ? null : _resolve(repoUrl, rawIcon),
      downloadUrl: rawDl.isEmpty ? '' : _resolve(repoUrl, rawDl),
      languages: langs,
      contentRating: j['contentRating'] is int
          ? j['contentRating'] as int
          : (j['nsfw'] is int ? j['nsfw'] as int : 0),
      baseUrl: rawBase.isEmpty ? null : rawBase,
      minAppVersion: j['minAppVersion']?.toString(),
      repoUrl: repoUrl,
    );
  }
}

/// Manifest extracted from `Payload/source.json` inside an `.aix` package.
class AidokuSourceManifest {
  final String id;
  final String name;
  final int version;
  final String? baseUrl;
  final List<String> languages;
  final int contentRating;
  final List<AidokuListing> listings;
  final String? iconUrl;
  final String? repoUrl;

  const AidokuSourceManifest({
    required this.id,
    required this.name,
    required this.version,
    this.baseUrl,
    this.languages = const ['en'],
    this.contentRating = 0,
    this.listings = const [],
    this.iconUrl,
    this.repoUrl,
  });

  factory AidokuSourceManifest.fromSourceJson(
    Map<String, dynamic> j, {
    String? iconUrl,
    String? repoUrl,
  }) {
    final info = j['info'] is Map
        ? Map<String, dynamic>.from(j['info'] as Map)
        : j;
    final langs = <String>[];
    if (info['languages'] is List) {
      for (final l in info['languages'] as List) {
        final s = l.toString().trim();
        if (s.isNotEmpty) langs.add(s);
      }
    } else if (info['lang'] != null) {
      langs.add(info['lang'].toString());
    }
    final listings = <AidokuListing>[];
    if (j['listings'] is List) {
      for (final item in j['listings'] as List) {
        if (item is Map) {
          listings.add(
            AidokuListing.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    String? baseUrl;
    if (info['url'] is String && (info['url'] as String).isNotEmpty) {
      baseUrl = info['url'] as String;
    } else if (info['urls'] is List && (info['urls'] as List).isNotEmpty) {
      baseUrl = (info['urls'] as List).first.toString();
    } else if (info['baseUrl'] is String) {
      baseUrl = info['baseUrl'] as String;
    }
    return AidokuSourceManifest(
      id: (info['id'] ?? '').toString().trim(),
      name: (info['name'] ?? info['id'] ?? 'Aidoku Source').toString().trim(),
      version: info['version'] is int
          ? info['version'] as int
          : int.tryParse('${info['version']}') ?? 1,
      baseUrl: baseUrl,
      languages: langs.isEmpty ? const ['en'] : langs,
      contentRating: info['contentRating'] is int
          ? info['contentRating'] as int
          : (info['nsfw'] is int ? info['nsfw'] as int : 0),
      listings: listings,
      iconUrl: iconUrl,
      repoUrl: repoUrl,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'version': version,
        if (baseUrl != null) 'baseUrl': baseUrl,
        'languages': languages,
        'contentRating': contentRating,
        'listings': listings.map((l) => l.toJson()).toList(),
        if (iconUrl != null) 'iconUrl': iconUrl,
        if (repoUrl != null) 'repoUrl': repoUrl,
      };

  factory AidokuSourceManifest.fromStoredJson(Map<String, dynamic> j) {
    final listings = <AidokuListing>[];
    if (j['listings'] is List) {
      for (final item in j['listings'] as List) {
        if (item is Map) {
          listings.add(AidokuListing.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return AidokuSourceManifest(
      id: (j['id'] ?? '').toString(),
      name: (j['name'] ?? j['id'] ?? '').toString(),
      version: j['version'] is int ? j['version'] as int : 1,
      baseUrl: j['baseUrl']?.toString(),
      languages: j['languages'] is List
          ? (j['languages'] as List).map((e) => e.toString()).toList()
          : const ['en'],
      contentRating: j['contentRating'] is int ? j['contentRating'] as int : 0,
      listings: listings,
      iconUrl: j['iconUrl']?.toString(),
      repoUrl: j['repoUrl']?.toString(),
    );
  }
}

/// Pure-Dart ZIP archive extractor for `.aix` packages.
///
/// Supports Stored (0) and Deflate (8) entries via `dart:io` `ZLibDecoder(raw: true)`.
Map<String, Uint8List> extractAixArchive(Uint8List zipBytes) {
  final view = ByteData.sublistView(zipBytes);
  final len = zipBytes.length;
  if (len < 22) {
    throw const FormatException('Invalid .aix archive (too short)');
  }

  // Locate End of Central Directory (0x06054b50) from the end of the file.
  var eocd = -1;
  final searchStart = (len - 65557).clamp(0, len - 22);
  for (var i = len - 22; i >= searchStart; i--) {
    if (view.getUint32(i, Endian.little) == 0x06054b50) {
      eocd = i;
      break;
    }
  }
  if (eocd == -1) {
    throw const FormatException('Invalid .aix archive (missing EOCD)');
  }

  final entryCount = view.getUint16(eocd + 10, Endian.little);
  final cdOffset = view.getUint32(eocd + 16, Endian.little);
  final files = <String, Uint8List>{};
  final rawInflate = ZLibDecoder(raw: true);

  var pos = cdOffset;
  for (var i = 0; i < entryCount; i++) {
    if (pos + 46 > len || view.getUint32(pos, Endian.little) != 0x02014b50) {
      break;
    }
    final method = view.getUint16(pos + 10, Endian.little);
    final compSize = view.getUint32(pos + 20, Endian.little);
    final nameLen = view.getUint16(pos + 28, Endian.little);
    final extraLen = view.getUint16(pos + 30, Endian.little);
    final commentLen = view.getUint16(pos + 32, Endian.little);
    final localOffset = view.getUint32(pos + 42, Endian.little);
    final name = utf8.decode(
      Uint8List.sublistView(zipBytes, pos + 46, pos + 46 + nameLen),
      allowMalformed: true,
    );
    pos += 46 + nameLen + extraLen + commentLen;

    if (name.endsWith('/')) continue;
    if (localOffset + 30 > len ||
        view.getUint32(localOffset, Endian.little) != 0x04034b50) {
      continue;
    }
    final localNameLen = view.getUint16(localOffset + 26, Endian.little);
    final localExtraLen = view.getUint16(localOffset + 28, Endian.little);
    final dataStart = localOffset + 30 + localNameLen + localExtraLen;
    if (dataStart + compSize > len) continue;
    final compressed = Uint8List.sublistView(
      zipBytes,
      dataStart,
      dataStart + compSize,
    );
    if (method == 0) {
      files[name] = Uint8List.fromList(compressed);
    } else if (method == 8) {
      files[name] = Uint8List.fromList(rawInflate.convert(compressed));
    }
  }
  return files;
}

/// Parses default values from an `.aix` `Payload/settings.json` file.
Map<String, Object?> parseAidokuDefaultSettings(Uint8List? settingsBytes) {
  final out = <String, Object?>{};
  if (settingsBytes == null || settingsBytes.isEmpty) return out;
  try {
    final decoded = jsonDecode(utf8.decode(settingsBytes, allowMalformed: true));
    void walk(Object? node) {
      if (node is List) {
        for (final item in node) {
          walk(item);
        }
      } else if (node is Map) {
        final key = node['key']?.toString();
        if (key != null && key.isNotEmpty && node.containsKey('default')) {
          out[key] = node['default'];
        }
        if (node['items'] is List) {
          walk(node['items']);
        }
      }
    }

    walk(decoded);
  } catch (_) {}
  return out;
}

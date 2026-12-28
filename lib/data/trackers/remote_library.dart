import 'media_ref.dart';

/// One title as a tracker has it: on the watchlist, watched, or paused part-way.
class RemoteTitle {
  RemoteTitle({
    required this.kind,
    required this.at,
    this.tmdb,
    this.imdb,
    this.tvdb,
    this.anilist,
    this.mal,
    this.title = '',
    this.year,
    this.season,
    this.episode,
    this.progress,
    this.runtime,
    this.episodes = const {},
    this.watched = const {},
    this.status,
    this.nextSeason,
    this.nextEpisode,
    this.nextName,
    this.nextAt,
  });

  final MediaKind kind;

  /// When it was listed, last watched, or paused (whichever list it's on).
  final DateTime at;
  int? tmdb;
  final String? imdb;
  final int? tvdb;
  int? anilist;
  final int? mal;
  final String title;
  final int? year;

  /// The episode last watched, or the one paused in. Anime count straight through (season 0).
  final int? season;
  final int? episode;

  /// Resume points: how far in, 0–100.
  final double? progress;

  /// Minutes, when the service says.
  final int? runtime;

  /// Episodes watched, keyed the way History keeps them ("S1E2").
  final Set<String> episodes;

  /// Everything of it watched there and when: each episode ("S1E2"; anime "S0E5") or the film
  /// ("film"), as History's watched marks key them. Simkl sends this for the whole library;
  /// empty where a service only says what was watched last.
  final Map<String, DateTime> watched;

  /// Simkl: the list it's on there (watching, plantowatch, hold, completed, dropped).
  final String? status;

  /// Simkl: the next episode to watch (`next_to_watch` / `next_to_watch_info`), when there is
  /// one. Anime count straight through (season 0).
  final int? nextSeason;
  final int? nextEpisode;
  final String? nextName;

  /// When [nextEpisode] comes out, if Simkl said.
  final DateTime? nextAt;

  /// When something of it was last watched there ([at] when nothing is listed in [watched]).
  DateTime get lastWatched => watched.isEmpty ? at : watched.values.reduce((a, b) => a.isAfter(b) ? a : b);

  /// VyseTV's key for it (`movie/1`, `tv/2`, `anime/3`), once its id is known.
  String? get key => switch (kind) {
    MediaKind.anime => anilist == null ? null : 'anime/$anilist',
    MediaKind.movie => tmdb == null ? null : 'movie/$tmdb',
    MediaKind.show => tmdb == null ? null : 'tv/$tmdb',
  };
}

/// What a tracker holds for this user.
class RemoteLibrary {
  RemoteLibrary({this.watchlist = const [], this.history = const [], this.resume = const [], this.listed = const [], this.cursor});

  final List<RemoteTitle> watchlist;
  final List<RemoteTitle> history;
  final List<RemoteTitle> resume;

  /// AniList: every anime on the list, whatever its status, so a title that
  /// moved from Planning to Watching isn't mistaken for one that was deleted.
  final List<RemoteTitle> listed;

  /// Simkl: its activity time from just before the read.
  final String? cursor;
}

int? asInt(Object? v) => v is num ? v.toInt() : int.tryParse('${v ?? ''}');

/// Simkl times are UTC. A string with no zone (`Z` or `±HH:MM`) is read as UTC, not as this
/// device's local time, so a pause is not compared against the wrong clock.
DateTime? asTime(Object? v) {
  if (v is! String) return null;
  final s = v.trim();
  if (s.isEmpty) return null;
  final iso = s.contains('T') ? s : s.replaceFirst(' ', 'T');
  final parsed = DateTime.tryParse(iso);
  if (parsed == null) return null;
  final zoned = iso.endsWith('Z') || RegExp(r'[+-]\d{2}:?\d{2}$').hasMatch(iso);
  if (zoned) return parsed.toUtc();
  return DateTime.utc(parsed.year, parsed.month, parsed.day, parsed.hour, parsed.minute, parsed.second, parsed.millisecond, parsed.microsecond);
}

/// "S01E04" (Simkl) as a season and episode.
(int, int)? parseEpisode(Object? v) {
  final m = RegExp(r'^S(\d+)E(\d+)$').firstMatch('${v ?? ''}');
  return m == null ? null : (int.parse(m[1]!), int.parse(m[2]!));
}

/// Episodes 1..[n] of an anime, as History keys them.
Set<String> animeEpisodes(int n) => {for (var e = 1; e <= n.clamp(0, 3000); e++) 'S0E$e'};

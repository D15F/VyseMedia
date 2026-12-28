import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../playback/watch_progress.dart';
import 'remote_library.dart';

/// Simkl titles still on the watching list, the next episode Simkl named for each, and every
/// title's list status (`watching`, `completed`, `hold`, `dropped`, `plantowatch`).
///
/// Continue watching's Up next uses this so a show last watched more than 90 days ago still
/// appears while Simkl says it is being watched, and so the next episode can be offered from
/// what Simkl already sent (`next_to_watch` / `next_to_watch_info`) without another TMDB or
/// AniList round. Titles Simkl lists as `hold` or `dropped` stay off Continue watching, the
/// same way Nuvio hides them. Kept on the device with the rest of the profile.
abstract final class SimklWatching {
  static const _key = 'trackers.simkl.watching';
  static const _statusKey = 'trackers.simkl.status';
  static const _seededKey = 'trackers.simkl.statusSeeded';

  static final _next = <String, _Next>{};
  static final _status = <String, String>{};
  static var _seeded = false;
  static SharedPreferences? _prefs;
  static Future<void>? _loading;

  /// Reads what was kept. Called with Up next at start, and again on a profile switch.
  static Future<void> initialize() => _loading ??= () async {
    final p = _prefs = await SharedPreferences.getInstance();
    try {
      final raw = p.getString(_key);
      if (raw != null) {
        (json.decode(raw) as Map).forEach((k, v) {
          final n = _Next.fromJson(v as Map);
          if (n != null) _next['$k'] = n;
        });
      }
    } catch (_) {}
    try {
      final raw = p.getString(_statusKey);
      if (raw != null) {
        (json.decode(raw) as Map).forEach((k, v) {
          if (v is String && v.isNotEmpty) _status['$k'] = v;
        });
      }
    } catch (_) {}
    _seeded = p.getBool(_seededKey) ?? false;
    WatchProgress.hold(_next.keys);
  }();

  static Future<void> reload() async {
    _next.clear();
    _status.clear();
    _seeded = false;
    _loading = null;
    await initialize();
  }

  /// Title keys Simkl still lists as watching.
  static Iterable<String> get keys => _next.keys;

  /// Whether the full status map has been filled (a first import, or a backfill read).
  static bool get statusesSeeded => _seeded;

  /// Whether [key] is a Simkl title still being watched (so Up next ignores the 90-day window).
  static bool holds(String key) => _next.containsKey(key);

  /// Whether Continue watching should leave [key] out: Simkl lists it as on hold or dropped.
  static bool hiddenFromContinue(String key) {
    final s = _status[key];
    return s == 'hold' || s == 'dropped';
  }

  /// The next episode Simkl named for [key], when it follows [after] (the finished episode
  /// History is on). Null when Simkl didn't name one, or the show has moved on since.
  static ({int season, int episode, String? name, DateTime? out})? next(String key, String after) {
    final n = _next[key];
    if (n == null || n.after != after) return null;
    return (season: n.season, episode: n.episode, name: n.name, out: n.out);
  }

  /// Merges [titles] from a library read or a delta. A watching title with a next episode is
  /// kept; one that left watching, or is caught up (`next_to_watch` null), is dropped. Titles
  /// the delta didn't mention stay as they were. Every title with a status updates the map
  /// Continue watching reads.
  static Future<void> remember(Iterable<RemoteTitle> titles) async {
    await initialize();
    var changed = false;
    var statusChanged = false;
    for (final t in titles) {
      final k = t.key;
      if (k == null) continue;
      if (t.status != null && t.status!.isNotEmpty && _status[k] != t.status) {
        _status[k] = t.status!;
        statusChanged = true;
      }
      if (t.status == 'watching' && t.nextSeason != null && t.nextEpisode != null) {
        final after = t.season != null && t.episode != null ? WatchProgress.itemKey(season: t.season, episode: t.episode) : '';
        final n = _Next(after: after, season: t.nextSeason!, episode: t.nextEpisode!, name: t.nextName, out: t.nextAt);
        final old = _next[k];
        if (old == null || old.after != n.after || old.season != n.season || old.episode != n.episode || old.name != n.name || old.out != n.out) {
          _next[k] = n;
          changed = true;
        }
      } else if (t.status != null && t.status != 'watching') {
        // moved to completed, dropped, hold or plan to watch: Up next must not keep it
        if (_next.remove(k) != null) changed = true;
      } else if (t.status == 'watching' && t.nextEpisode == null) {
        if (_next.remove(k) != null) changed = true;
      }
    }
    if (changed) WatchProgress.hold(_next.keys);
    if (changed || statusChanged) await _save();
  }

  /// Marks the status map as filled, once a full library read and its id lookups succeeded.
  static Future<void> markStatusesSeeded() async {
    await initialize();
    if (_seeded) return;
    _seeded = true;
    final p = _prefs ?? await SharedPreferences.getInstance();
    await p.setBool(_seededKey, true);
  }

  /// Drops every title (Simkl disconnected).
  static Future<void> forget() async {
    await initialize();
    _next.clear();
    _status.clear();
    _seeded = false;
    WatchProgress.hold(const []);
    final p = _prefs ?? await SharedPreferences.getInstance();
    await p.remove(_key);
    await p.remove(_statusKey);
    await p.remove(_seededKey);
  }

  static Future<void> _save() async {
    final p = _prefs ?? await SharedPreferences.getInstance();
    await p.setString(_key, json.encode({for (final MapEntry(:key, :value) in _next.entries) key: value.toJson()}));
    await p.setString(_statusKey, json.encode(_status));
  }
}

class _Next {
  const _Next({required this.after, required this.season, required this.episode, this.name, this.out});

  /// The finished episode this follows ("S1E3"); empty when nothing of it was watched yet.
  final String after;
  final int season;
  final int episode;
  final String? name;
  final DateTime? out;

  Map<String, dynamic> toJson() => {
    'a': after,
    's': season,
    'e': episode,
    if (name != null) 'n': name,
    if (out != null) 'o': out!.millisecondsSinceEpoch,
  };

  static _Next? fromJson(Map j) {
    try {
      return _Next(
        after: '${j['a'] ?? ''}',
        season: j['s'] as int,
        episode: j['e'] as int,
        name: j['n'] as String?,
        out: j['o'] == null ? null : DateTime.fromMillisecondsSinceEpoch(j['o'] as int),
      );
    } catch (_) {
      return null;
    }
  }
}

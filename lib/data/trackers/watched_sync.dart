import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../app_settings.dart';
import '../catalog/tmdb.dart' show Media;
import '../playback/watch_progress.dart';
import 'library_import.dart';
import 'media_ref.dart';
import 'remote_library.dart';
import 'simkl_tracker.dart';
import 'simkl_watching.dart';
import 'token_store.dart';
import 'tracker.dart';
import 'trakt_tracker.dart';
import 'wetrakr_tracker.dart';

/// What you watch on Trakt, Simkl and WeTrakr (with another app, or marked on their sites) comes into
/// VyseTV: films and episodes watched there are ticked here, and History and Continue watching
/// follow. It looks at app start and when the app comes back, at most every 15 minutes for
/// Trakt, 30 for WeTrakr, 15 minutes for Simkl PRO/VIP and 60 minutes for a free or unknown
/// Simkl account (2 hours when that account's daily allowance is running low), and only asks
/// for more when the service says something was watched since the last look.
///
/// What comes in is never sent anywhere: not back to that service, not to the other one. It
/// reaches your other devices through Vyse Sync like anything else in History, and they don't
/// send it on either. Watched is a union: something already watched here is left as it is, and
/// something marked unwatched here after the watch there stays unwatched
/// ([WatchProgress.withWatched]).
class WatchedSync {
  static const _traktEvery = Duration(minutes: 15);
  static const _wetrakrEvery = Duration(minutes: 30);

  /// Where the first look starts: the whole history (a library of years, all of it ticked).
  static final firstLook = DateTime.utc(1970);

  /// Titles new to VyseTV that get a History entry per look, newest first; the rest are ticked
  /// all the same ([WatchProgress.keepWatched]), without one.
  static const newTitles = 100;

  static bool _busy = false;
  static Future<int>? _pulling;

  /// Before playback starts: if Simkl is connected and the last look is older than 30 seconds,
  /// or a look is already running, wait up to 3 seconds for `/sync/activities` and playback so
  /// a newer pause from another app is used. Offline or slow, playback still starts.
  static Future<void> beforePlayback() async {
    try {
      await _beforePlayback().timeout(const Duration(seconds: 3));
    } catch (_) {}
  }

  static Future<void> _beforePlayback() async {
    if (!AppSettings.simklScrobble.value) return;
    if (await TokenStore.read(TrackerId.simkl) == null) return;
    if ((SimklTracker.remaining ?? 500) < 50) return;
    final pending = _pulling;
    if (pending != null) {
      await pending;
      return;
    }
    final p = await SharedPreferences.getInstance();
    final last = DateTime.fromMillisecondsSinceEpoch(p.getInt(_k(TrackerId.simkl, 'at')) ?? 0);
    if (DateTime.now().difference(last) < const Duration(seconds: 30)) return;
    await pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
  }

  // ("watched2": every copy looks at the whole history once more, now that none of it is dropped)
  static String _k(TrackerId id, String what) => 'trackers.${id.name}.watched2.$what';

  /// Looks at the services [on] says to (signed in, and "Scrobble what I watch" on), each when
  /// it's due ([force]: now). Returns how many titles changed.
  static Future<int> pull({required bool Function(TrackerId id) on, TrackerId? only, bool force = false, bool launch = false}) {
    if (_busy) return _pulling ?? Future.value(0);
    _busy = true;
    final done = _pull(on: on, only: only, force: force, launch: launch);
    _pulling = done;
    return done.whenComplete(() {
      if (identical(_pulling, done)) _pulling = null;
    });
  }

  static Future<int> _pull({required bool Function(TrackerId id) on, TrackerId? only, bool force = false, bool launch = false}) async {
    try {
      final p = await SharedPreferences.getInstance();
      var n = 0;
      for (final id in const [TrackerId.trakt, TrackerId.simkl, TrackerId.wetrakr]) {
        if ((only != null && id != only) || !on(id)) continue;
        final last = DateTime.fromMillisecondsSinceEpoch(p.getInt(_k(id, 'at')) ?? 0);
        if (id == TrackerId.simkl) await SimklTracker.ensurePlan();
        var every = switch (id) {
          TrackerId.trakt => _traktEvery,
          TrackerId.wetrakr => _wetrakrEvery,
          _ => SimklTracker.pollEvery(),
        };
        // a cold start or coming back to the app, on PRO/VIP, looks now; 30 seconds keeps
        // rapid restarts and resume flickers from spamming /sync/activities
        if (launch && id == TrackerId.simkl && (SimklTracker.accountType == 'pro' || SimklTracker.accountType == 'vip')) {
          every = const Duration(seconds: 30);
        }
        if (!force && DateTime.now().difference(last) < every) continue;
        // the user's other Simkl apps share the daily allowance: keep the last of it for scrobbles
        if (id == TrackerId.simkl && (SimklTracker.remaining ?? 500) < 50) continue;
        try {
          n += await switch (id) {
            TrackerId.trakt => _trakt(p),
            TrackerId.wetrakr => _wetrakr(p),
            _ => _simkl(p),
          };
          await p.setInt(_k(id, 'at'), DateTime.now().millisecondsSinceEpoch);
        } catch (_) {
          // offline, signed out or busy: the next look tries again from the same place
        }
      }
      return n;
    } finally {
      _busy = false;
    }
  }

  static Future<int> _trakt(SharedPreferences p) async {
    const id = TrackerId.trakt;
    final saved = DateTime.tryParse(p.getString(_k(id, 'since')) ?? '');
    final since = saved ?? firstLook;
    final r = await TraktTracker.watchedSince(since, movies: p.getString(_k(id, 'movies')), episodes: p.getString(_k(id, 'episodes')));
    final n = await apply(r.plays, first: saved == null);
    // next time from Trakt's own latest watched time (its clock, not this device's), less a
    // minute to be safe: a play seen twice changes nothing
    var next = since;
    for (final t in [DateTime.tryParse(r.movies), DateTime.tryParse(r.episodes)]) {
      if (t != null && t.subtract(const Duration(minutes: 1)).isAfter(next)) next = t.subtract(const Duration(minutes: 1));
    }
    await p.setString(_k(id, 'since'), next.toUtc().toIso8601String());
    await p.setString(_k(id, 'movies'), r.movies);
    await p.setString(_k(id, 'episodes'), r.episodes);
    return n;
  }

  static Future<int> _simkl(SharedPreferences p) async {
    const id = TrackerId.simkl;
    await SimklWatching.initialize();
    // installs that already synced on this branch have a cursor but no status map: read the
    // whole library once so hold/dropped titles already in History leave Continue watching
    final backfill = !SimklWatching.statusesSeeded;
    final cursor = backfill ? null : p.getString(_k(id, 'cursor'));
    final savedPlayback = p.getString(_k(id, 'playback'));
    final r = await SimklTracker.watchedSince(cursor, from: firstLook.toIso8601String());
    await SimklTracker.syncPlan(r.settings);
    var n = 0;
    var idsOk = true;
    if (r.watched.isNotEmpty || r.watching.isNotEmpty || backfill) {
      idsOk = await LibraryImport.resolveIds([...r.watched, ...r.watching], wide: cursor == null);
      n += await apply(r.watched, first: cursor == null, resolved: true);
      await SimklWatching.remember(r.watching);
      if (backfill && idsOk) await SimklWatching.markStatusesSeeded();
      WatchProgress.hold({
        ...WatchProgress.entries.value.where((e) => e.inContinue && !SimklWatching.hiddenFromContinue(e.media.key)).map((e) => e.media.key),
        ...SimklWatching.keys,
      });
    }
    // playback only when Simkl says a pause moved, or this copy has never read it (an upgrade)
    final playMoved = backfill || savedPlayback == null || (r.playback != null && r.playback != savedPlayback);
    var playOk = true;
    if (playMoved) {
      final resume = await SimklTracker.playback();
      playOk = await LibraryImport.resolveIds(resume, wide: cursor == null);
      final media = resume.isEmpty ? <String, ({Media media, int? runtime})>{} : await LibraryImport.mediaFor(resume);
      playOk = playOk && resume.every((t) => t.key != null && media.containsKey(t.key));
      if (resume.isNotEmpty) n += await LibraryImport.applyResume(resume, media: media);
      // a pause that left Simkl (finished or cleared on another device) leaves Continue
      // watching here too, unless this device recorded newer progress after that pause
      if (playOk) n += await _reconcilePlayback(p, resume);
      WatchProgress.hold({
        ...WatchProgress.entries.value.where((e) => e.inContinue && !SimklWatching.hiddenFromContinue(e.media.key)).map((e) => e.media.key),
        ...SimklWatching.keys,
        for (final t in resume)
          if (t.key != null && !SimklWatching.hiddenFromContinue(t.key!)) t.key!,
      });
      if (playOk && r.playback != null) await p.setString(_k(id, 'playback'), r.playback!);
    }
    // don't step past titles whose TMDB or AniList lookup failed or hit the budget
    if (idsOk && playOk && r.cursor != null) await p.setString(_k(id, 'cursor'), r.cursor!);
    return n;
  }

  static Future<int> _wetrakr(SharedPreferences p) async {
    const id = TrackerId.wetrakr;
    final movies = p.getString(_k(id, 'movies')), episodes = p.getString(_k(id, 'episodes'));
    final r = await WeTrakrTracker.watchedSince(movies: movies, episodes: episodes, firstLook: firstLook);
    final n = await apply(r.plays, first: movies == null && episodes == null);
    await p.setString(_k(id, 'movies'), r.movies);
    await p.setString(_k(id, 'episodes'), r.episodes);
    return n;
  }

  /// Starts over (a service disconnected: another account may be connected next).
  static Future<void> forget(TrackerId id) async {
    final p = await SharedPreferences.getInstance();
    for (final what in const ['at', 'since', 'movies', 'episodes', 'cursor', 'playback', 'paused']) {
      await p.remove(_k(id, what));
    }
    if (id == TrackerId.simkl) await SimklTracker.forgetPlan();
  }

  /// Drops Simkl-synced pauses that `/sync/playback` no longer lists, unless this device
  /// recorded progress after the remote pause. Then remembers the pauses that are still there.
  static Future<int> _reconcilePlayback(SharedPreferences p, List<RemoteTitle> resume) async {
    const id = TrackerId.simkl;
    final before = _pausedAt(p.getString(_k(id, 'paused')));
    final now = {for (final t in resume) if (t.key != null) t.key!: t.at};
    var n = 0;
    for (final MapEntry(key: k, value: paused) in before.entries) {
      if (now.containsKey(k)) continue;
      final e = WatchProgress.entries.value.where((x) => x.media.key == k).firstOrNull;
      if (e == null || !e.inContinue) continue;
      final played = e.playedAt;
      if (played != null && played.isAfter(paused)) continue; // carried on here after the remote pause
      if (played == null && e.updated.isAfter(paused) && !e.seen(WatchProgress.itemKey(season: e.season, episode: e.episode))) continue;
      final item = WatchProgress.itemKey(season: e.season, episode: e.episode);
      if (e.seen(item) || WatchProgress.isSeen(e.media, season: e.season, episode: e.episode)) {
        // watched there, and no playback left: the partial watch here is stale
        _finishPartial(e);
      } else {
        WatchProgress.dismiss(e.media);
      }
      n++;
    }
    // a partial watch whose episode Simkl already counts as watched, with no playback of its own
    for (final e in WatchProgress.continueWatching) {
      if (now.containsKey(e.media.key)) continue;
      final item = WatchProgress.itemKey(season: e.season, episode: e.episode);
      final mark = e.marks[item] ?? 0;
      final played = e.playedAt ?? e.updated;
      if (mark <= 0 || (e.playedAt != null && mark < played.millisecondsSinceEpoch)) continue;
      if (!e.seen(item) && !WatchProgress.isSeen(e.media, season: e.season, episode: e.episode)) continue;
      _finishPartial(e);
      n++;
    }
    await p.setString(_k(id, 'paused'), json.encode({for (final MapEntry(:key, :value) in now.entries) key: value.toUtc().toIso8601String()}));
    return n;
  }

  static void _finishPartial(WatchEntry e) {
    if (e.season != null && e.episode != null) {
      WatchProgress.markEpisodes(e.media, [(season: e.season!, number: e.episode!, name: e.episodeName, runtime: e.duration.inMinutes)], watched: true);
    } else {
      WatchProgress.markFilm(e.media, watched: true, runtime: e.duration.inMinutes);
    }
  }

  static Map<String, DateTime> _pausedAt(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final j = json.decode(raw);
      if (j is! Map) return {};
      return {
        for (final MapEntry(:key, :value) in j.entries)
          if (DateTime.tryParse('$value') case final DateTime at) '$key': at,
      };
    } catch (_) {
      return {};
    }
  }

  /// Puts [watched] (one per film or episode watched there) into History, and ticks what
  /// doesn't get an entry there. [first]: a service's first look, which may need many more
  /// IMDb-only titles looked up. Returns how many titles changed.
  static Future<int> apply(List<RemoteTitle> watched, {bool first = false, bool resolved = false}) async {
    if (watched.isEmpty) return 0;
    if (!resolved) await LibraryImport.resolveIds(watched, wide: first);
    final byTitle = <String, Map<String, DateTime>>{};
    final firstOf = <String, RemoteTitle>{};
    for (final t in watched) {
      final k = t.key;
      if (k == null) continue;
      final episode = t.season != null && t.episode != null;
      if (t.kind == MediaKind.show && !episode) continue;
      final item = episode ? WatchProgress.itemKey(season: t.season, episode: t.episode) : WatchProgress.film;
      final items = byTitle[k] ??= {};
      if (items[item] == null || t.at.isAfter(items[item]!)) items[item] = t.at;
      firstOf[k] ??= t;
    }
    DateTime latest(String k) => byTitle[k]!.values.reduce((a, b) => a.isAfter(b) ? a : b);
    final here = <String, Media>{for (final e in WatchProgress.entries.value) e.media.key: e.media};
    final watching = {for (final t in watched) if (t.status == 'watching') ?t.key};
    final fresh = byTitle.keys.where((k) => !here.containsKey(k)).toList()
      ..sort((a, b) {
        final aw = watching.contains(a) ? 0 : 1, bw = watching.contains(b) ? 0 : 1;
        if (aw != bw) return aw - bw;
        return latest(b).compareTo(latest(a));
      });
    // watching titles always get a History entry (Up next needs one); the rest, the newest
    // [newTitles]
    final take = [
      ...fresh.where(watching.contains),
      ...fresh.where((k) => !watching.contains(k)).take(newTitles),
    ];
    final found = await LibraryImport.mediaFor([for (final k in take) firstOf[k]!]);
    final n = WatchProgress.applyWatched([
      for (final MapEntry(key: k, value: items) in byTitle.entries)
        if (here[k] ?? found[k]?.media case final m?) (media: m, items: items, runtime: found[k]?.runtime),
    ]);
    // the rest (past [newTitles], or no details to be had) ticked without a History entry
    return n + WatchProgress.keepWatched({
      for (final MapEntry(key: k, value: items) in byTitle.entries)
        if (here[k] == null && found[k] == null) k: items,
    });
  }
}

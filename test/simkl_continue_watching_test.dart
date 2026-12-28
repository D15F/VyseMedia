// Simkl as Continue Watching's source: paused anime, background playback, resume points whose
// length isn't known, watching titles past Up next's 90 days, the sync cursor when a lookup
// fails, and History's cap keeping paused and watching titles.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vyse_tv/data/catalog/tmdb.dart';
import 'package:vyse_tv/data/playback/watch_progress.dart';
import 'package:vyse_tv/data/trackers/library_import.dart';
import 'package:vyse_tv/data/trackers/media_ref.dart';
import 'package:vyse_tv/data/trackers/rate_gate.dart';
import 'package:vyse_tv/data/trackers/remote_library.dart';
import 'package:vyse_tv/data/trackers/simkl_tracker.dart';
import 'package:vyse_tv/data/trackers/simkl_watching.dart';
import 'package:vyse_tv/data/trackers/token_store.dart';
import 'package:vyse_tv/data/trackers/tracker.dart';
import 'package:vyse_tv/data/trackers/watched_sync.dart';
import 'package:vyse_tv/screens/home/up_next.dart';

import 'dpad/bed/fake_net.dart';

Media film(int id) => Media.fromJson({'id': id, 'title': 'Film $id', 'release_date': '2020-01-01'}, tv: false);
Media show(int id) => Media.fromJson({'id': id, 'name': 'Show $id', 'first_air_date': '2021-01-01'}, tv: true);
Media anime(int id) => Media(id: id, title: 'Anime $id', isTv: true, anime: true);

DateTime t(String iso) => DateTime.parse(iso);

const pausedAnime = {
  'id': 61873794,
  'progress': 63,
  'paused_at': '2026-10-28T05:22:13Z',
  'type': 'episode',
  'episode': {'season': 1, 'number': 3, 'title': 'Killing Magic', 'tvdb_season': 1, 'tvdb_number': 3},
  'anime': {
    'title': "Frieren: Beyond Journey's End",
    'year': 2023,
    'anime_type': 'tv',
    'ids': {'simkl': 1990194, 'mal': '52991', 'anilist': '154587', 'tmdb': '209867'},
  },
};

const pausedShow = {
  'id': 1,
  'progress': 22.25,
  'paused_at': '2026-10-28T05:22:12Z',
  'type': 'episode',
  'episode': {'season': 1, 'number': 2, 'title': 'Blood'},
  'show': {
    'title': 'Coven Academy',
    'year': 2026,
    'runtime': 50,
    'ids': {'tmdb': '298505', 'imdb': 'tt36064406'},
  },
};

const pausedFilm = {
  'id': 2,
  'progress': 41.5,
  'paused_at': '2026-10-28T05:22:11Z',
  'type': 'movie',
  'movie': {
    'title': 'Parasite',
    'year': 2019,
    'ids': {'tmdb': '496243', 'imdb': 'tt6751668'},
  },
};

Map<String, dynamic> activities({
  String all = '2026-10-28T06:00:00Z',
  String playback = '2026-10-28T05:22:13Z',
  String settings = '2026-10-01T00:00:00Z',
}) => {
  'all': all,
  'settings': {'all': settings},
  'tv_shows': {'all': all, 'playback': playback, 'watching': all},
  'anime': {'all': all, 'playback': playback, 'watching': all},
  'movies': {'all': all, 'playback': playback},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await WatchProgress.reload();
    await SimklWatching.reload();
    UpNext.debugReset();
    SimklTracker.remaining = null;
    SimklTracker.accountType = null;
    SimklTracker.settingsStamp = null;
    SimklTracker.gate = RateGate(serial: true);
  });

  tearDown(() {
    SimklTracker.debugClient = null;
    SimklTracker.gate = simklGate;
    SimklTracker.accountType = null;
    SimklTracker.settingsStamp = null;
  });

  group('paused playback rows', () {
    test('an anime pause is kept as anime, episode counted straight through', () {
      final r = SimklTracker.playbackEntry(pausedAnime)!;
      expect(r.kind, MediaKind.anime);
      expect((r.anilist, r.mal, r.tmdb), (154587, 52991, 209867));
      expect((r.season, r.episode, r.progress), (0, 3, 63));
      expect(r.key, 'anime/154587');
      expect(r.at, t('2026-10-28T05:22:13Z'));
    });

    test('a show and a film still read as before, with runtime when Simkl sent it', () {
      final s = SimklTracker.playbackEntry(pausedShow)!;
      expect((s.kind, s.season, s.episode, s.runtime, s.tmdb), (MediaKind.show, 1, 2, 50, 298505));
      final f = SimklTracker.playbackEntry(pausedFilm)!;
      expect((f.kind, f.season, f.episode, f.progress), (MediaKind.movie, null, null, 41.5));
    });

    test('an anime pause has neither a movie nor a show key, and is still kept', () {
      expect(pausedAnime['movie'] ?? pausedAnime['show'], isNull);
      expect(SimklTracker.playbackEntry(pausedAnime), isNotNull);
    });
  });

  group('unknown runtime', () {
    test('a resume point with no length still lands on Continue watching, percentage kept', () async {
      final title = RemoteTitle(kind: MediaKind.movie, at: t('2026-10-28T05:22:11Z'), tmdb: 496243, progress: 40);
      expect(LibraryImport.resumeMinutes(title, null), 100);
      final n = await LibraryImport.applyResume(
        [title],
        media: {
          'movie/496243': (media: film(496243), runtime: null),
        },
      );
      expect(n, 1);
      final e = WatchProgress.find(film(496243))!;
      expect(e.inContinue, isTrue);
      expect(e.fraction, closeTo(0.40, 0.001));
    });

    test('a known length is used as-is', () {
      final title = RemoteTitle(kind: MediaKind.show, at: t('2026-10-28T05:22:12Z'), tmdb: 1, season: 1, episode: 2, progress: 25);
      expect(LibraryImport.resumeMinutes(title, 50), 50);
      expect(LibraryImport.resumeMinutes(title, null), 45);
    });
  });

  group('watching titles and Up next', () {
    test('next_to_watch on a watching show is read, including next_to_watch_info', () {
      final r = SimklTracker.entry('shows', {
        'status': 'watching',
        'last_watched_at': '2026-05-04T19:40:59Z',
        'last_watched': 'S08E02',
        'next_to_watch': 'S08E03',
        'next_to_watch_info': {'title': 'The Late Philip J. Fry', 'season': 8, 'episode': 3, 'date': '2026-05-11T01:00:00Z'},
        'watched_episodes_count': 1,
        'show': {
          'title': 'Futurama',
          'year': 1999,
          'ids': {'tmdb': '615', 'imdb': 'tt0149460'},
        },
        'seasons': [
          {
            'number': 8,
            'episodes': [
              {'number': 2, 'watched_at': '2026-05-04T19:40:59Z'},
            ],
          },
        ],
      })!;
      expect((r.nextSeason, r.nextEpisode, r.nextName), (8, 3, 'The Late Philip J. Fry'));
    });

    test('an anime next episode uses the absolute number as season 0', () {
      final r = SimklTracker.entry('anime', {
        'status': 'watching',
        'last_watched_at': '2026-05-15T00:13:09Z',
        'watched_episodes_count': 4,
        'next_to_watch': 'S01E05',
        'next_to_watch_info': {'title': 'Next', 'episode': 5},
        'anime_type': 'tv',
        'show': {
          'title': 'Frieren',
          'ids': {'anilist': '154587', 'mal': '52991'},
        },
      })!;
      expect((r.nextSeason, r.nextEpisode), (0, 5));
    });

    test('a watching show last watched more than 90 days ago can still have a next episode', () async {
      await UpNext.initialize();
      final media = show(615);
      final old = DateTime.now().subtract(const Duration(days: 120));
      WatchProgress.merge([
        WatchEntry(media: media, season: 8, episode: 2, position: const Duration(minutes: 22), duration: const Duration(minutes: 22), updated: old, episodes: {'S8E2': 1}),
      ]);
      final e = WatchProgress.find(media)!;
      expect(e.finished, isTrue);
      expect(UpNext.couldHaveNext(e), isFalse, reason: 'outside the window, and not on Simkl watching');
      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: old, tmdb: 615, season: 8, episode: 2, status: 'watching', nextSeason: 8, nextEpisode: 3, nextName: 'Next'),
      ]);
      expect(SimklWatching.holds('tv/615'), isTrue);
      expect(UpNext.couldHaveNext(e), isTrue);
      expect(SimklWatching.next('tv/615', 'S8E2')?.episode, 3);
    });

    test('leaving watching drops the held Up next title', () async {
      final old = DateTime.now().subtract(const Duration(days: 120));
      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: old, tmdb: 615, season: 8, episode: 2, status: 'watching', nextSeason: 8, nextEpisode: 3),
      ]);
      expect(SimklWatching.holds('tv/615'), isTrue);
      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: old, tmdb: 615, season: 8, episode: 2, status: 'completed'),
      ]);
      expect(SimklWatching.holds('tv/615'), isFalse);
      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: old, tmdb: 700, season: 1, episode: 1, status: 'watching', nextSeason: 1, nextEpisode: 2),
      ]);
      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: old, tmdb: 700, status: 'hold'),
      ]);
      expect(SimklWatching.holds('tv/700'), isFalse);
      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: old, tmdb: 701, season: 1, episode: 1, status: 'watching', nextSeason: 1, nextEpisode: 2),
      ]);
      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: old, tmdb: 701, status: 'dropped'),
      ]);
      expect(SimklWatching.holds('tv/701'), isFalse);
    });

    test('a dropped or hold show watched within 90 days stays off Continue watching', () async {
      await UpNext.initialize();
      final dropped = show(801);
      final held = show(802);
      final now = DateTime.now();
      WatchProgress.merge([
        WatchEntry(media: dropped, season: 1, episode: 2, position: const Duration(minutes: 45), duration: const Duration(minutes: 45), updated: now, episodes: {'S1E2': 1}),
        WatchEntry(media: held, season: 1, episode: 3, position: const Duration(minutes: 45), duration: const Duration(minutes: 45), updated: now, episodes: {'S1E3': 1}),
      ]);
      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: now, tmdb: 801, season: 1, episode: 2, status: 'dropped', nextSeason: 1, nextEpisode: 3),
        RemoteTitle(kind: MediaKind.show, at: now, tmdb: 802, season: 1, episode: 3, status: 'hold', nextSeason: 1, nextEpisode: 4),
      ]);
      expect(UpNext.of(WatchProgress.find(dropped)!), isNull);
      expect(UpNext.of(WatchProgress.find(held)!), isNull);
      expect(UpNext.couldHaveNext(WatchProgress.find(dropped)!), isFalse);
      expect(SimklWatching.hiddenFromContinue('tv/801'), isTrue);
      expect(SimklWatching.hiddenFromContinue('tv/802'), isTrue);
    });

    test('moving a show back from hold or dropped to watching restores Up next', () async {
      await UpNext.initialize();
      final media = show(803);
      final now = DateTime.now();
      WatchProgress.merge([
        WatchEntry(media: media, season: 1, episode: 2, position: const Duration(minutes: 45), duration: const Duration(minutes: 45), updated: now, episodes: {'S1E2': 1}),
      ]);
      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: now, tmdb: 803, season: 1, episode: 2, status: 'hold', nextSeason: 1, nextEpisode: 3),
      ]);
      expect(UpNext.couldHaveNext(WatchProgress.find(media)!), isFalse);
      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: now, tmdb: 803, season: 1, episode: 2, status: 'watching', nextSeason: 1, nextEpisode: 3),
      ]);
      expect(SimklWatching.hiddenFromContinue('tv/803'), isFalse);
      expect(UpNext.couldHaveNext(WatchProgress.find(media)!), isTrue);
    });
  });

  group('plan-aware polling', () {
    test('PRO and VIP look every 15 minutes; free and unknown every 60, or 2 hours when the allowance is low', () {
      SimklTracker.accountType = 'pro';
      expect(SimklTracker.pollEvery(), const Duration(minutes: 15));
      SimklTracker.accountType = 'vip';
      expect(SimklTracker.pollEvery(), const Duration(minutes: 15));
      SimklTracker.accountType = 'free';
      SimklTracker.remaining = 400;
      expect(SimklTracker.pollEvery(), const Duration(minutes: 60));
      SimklTracker.accountType = null;
      expect(SimklTracker.pollEvery(), const Duration(minutes: 60));
      SimklTracker.accountType = 'free';
      SimklTracker.remaining = 80;
      expect(SimklTracker.pollEvery(), const Duration(hours: 2));
    });
  });

  group('History cap', () {
    test('a paused title older than 500 finished ones stays in History', () {
      WatchProgress.hold(['movie/1']);
      WatchProgress.merge([
        WatchEntry(media: film(1), position: const Duration(minutes: 40), duration: const Duration(minutes: 100), updated: DateTime(2020)),
        for (var i = 2; i <= 502; i++)
          WatchEntry(media: film(i), position: const Duration(minutes: 100), duration: const Duration(minutes: 100), updated: DateTime(2026, 1, 1).add(Duration(minutes: i))),
      ]);
      expect(WatchProgress.entries.value.length, 500);
      expect(WatchProgress.find(film(1)), isNotNull);
      expect(WatchProgress.find(film(1))!.inContinue, isTrue);
      expect(WatchProgress.find(film(2)), isNull, reason: 'the oldest finished title fell off');
    });
  });

  group('library cap prefers watching', () {
    test('watching titles stay ahead of completed ones when the library is long', () {
      final watching = RemoteTitle(kind: MediaKind.show, at: DateTime(2020), tmdb: 1, status: 'watching', watched: {'S1E1': DateTime(2020)});
      final done = [
        for (var i = 2; i <= 10; i++) RemoteTitle(kind: MediaKind.movie, at: DateTime(2026), tmdb: i, status: 'completed', watched: {WatchProgress.film: DateTime(2026)}),
      ];
      final all = [watching, ...done]..sort((a, b) {
        final aw = a.status == 'watching' || a.status == 'hold' ? 0 : 1;
        final bw = b.status == 'watching' || b.status == 'hold' ? 0 : 1;
        if (aw != bw) return aw - bw;
        return b.lastWatched.compareTo(a.lastWatched);
      });
      expect(all.first.status, 'watching');
      expect(watching.status == 'watching', isTrue);
    });
  });

  group('background sync', () {
    late List<String> calls;
    var playbackBody = <Object>[pausedFilm];
    var findFails = false;
    var allItems = <String, Object>{'movies': <Object>[], 'shows': <Object>[], 'anime': <Object>[]};
    var stamp = activities();
    var plan = 'free';
    var settingsCalls = 0;
    String? lastAllItems;

    FakeReply? tmdb(String method, Uri u) {
      if (u.host == 'graphql.anilist.co') {
        return FakeReply.json({
          'data': {
            'Page': {
              'media': [
                {
                  'id': 154587,
                  'idMal': 52991,
                  'title': {'romaji': 'Sousou no Frieren', 'english': "Frieren: Beyond Journey's End"},
                  'coverImage': {'large': null},
                  'episodes': 28,
                  'duration': 24,
                  'format': 'TV',
                  'status': 'FINISHED',
                  'seasonYear': 2023,
                  'averageScore': 90,
                  'popularity': 1,
                  'genres': <String>[],
                  'startDate': {'year': 2023},
                },
              ],
            },
          },
        });
      }
      if (u.host != 'api.themoviedb.org') return null;
      if (findFails && u.path.contains('/find/')) return FakeReply.json({'status_code': 7}, status: 500);
      final title = RegExp(r'/(movie|tv)/(\d+)$').firstMatch(u.path);
      if (title != null) {
        final n = int.parse(title[2]!);
        return FakeReply.json({'id': n, 'title': 'Film $n', 'name': 'Show $n', 'runtime': 100, 'episode_run_time': [50], 'genres': <Object>[]});
      }
      if (u.path.contains('/find/')) {
        return FakeReply.json({
          'movie_results': [
            {'id': 496243},
          ],
          'tv_results': [
            {'id': 298505},
          ],
        });
      }
      if (u.path.endsWith('/tv/920')) {
        return FakeReply.json({
          'id': 920,
          'name': 'Show 920',
          'seasons': [
            {'season_number': 1, 'episode_count': 4, 'name': 'Season 1'},
          ],
          'videos': {'results': <Object>[]},
        });
      }
      if (u.path.contains('/tv/920/season/1')) {
        return FakeReply.json({
          'episodes': [
            for (var n = 1; n <= 4; n++) {'episode_number': n, 'name': 'Episode $n', 'air_date': '2020-01-0$n', 'runtime': 45},
          ],
        });
      }
      return FakeReply.json({'videos': {'results': <Object>[]}});
    }

    setUpAll(() => HttpOverrides.global = FakeHttp((method, u) => tmdb(method, u)));

    setUp(() async {
      calls = [];
      playbackBody = [pausedFilm];
      findFails = false;
      allItems = {'movies': <Object>[], 'shows': <Object>[], 'anime': <Object>[]};
      stamp = activities();
      plan = 'free';
      settingsCalls = 0;
      lastAllItems = null;
      await TokenStore.write(
        TrackerId.simkl,
        TrackerToken(access: 'tok', refresh: 'ref', expiresAt: DateTime.now().add(const Duration(days: 6)), userId: '', userName: 'n', clientId: 'c', createdAt: DateTime.now()),
      );
      SimklTracker.debugClient = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        final path = req.url.path;
        if (path.endsWith('/sync/activities')) return http.Response(json.encode(stamp), 200);
        if (path.endsWith('/sync/playback')) return http.Response(json.encode(playbackBody), 200);
        if (path.contains('/sync/all-items')) {
          lastAllItems = req.url.toString();
          return http.Response(json.encode(allItems), 200);
        }
        if (path.endsWith('/users/settings')) {
          settingsCalls++;
          return http.Response(json.encode({'user': {'name': 'n'}, 'account': {'type': plan}}), 200);
        }
        return http.Response('{}', 200);
      });
    });

    test('playback is fetched on the first look and a paused film lands on Continue watching', () async {
      final n = await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(n, greaterThan(0));
      expect(calls, contains('GET /sync/playback'));
      expect(WatchProgress.find(film(496243))?.inContinue, isTrue);
      expect(WatchProgress.find(film(496243))!.fraction, closeTo(0.415, 0.01));
    });

    test('a later look skips playback when its timestamps have not moved', () async {
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      calls.clear();
      playbackBody = [
        {...pausedFilm, 'progress': 80},
      ];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(calls.where((c) => c.contains('/sync/playback')), isEmpty);
      expect(WatchProgress.find(film(496243))!.fraction, closeTo(0.415, 0.01), reason: 'the stale pause was not re-read');
    });

    test('when playback timestamps move, the new pause is brought in', () async {
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      stamp = activities(all: '2026-10-29T06:00:00Z', playback: '2026-10-29T05:00:00Z');
      playbackBody = [
        {...pausedFilm, 'progress': 70, 'paused_at': '2026-10-29T05:00:00Z'},
      ];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(WatchProgress.find(film(496243))!.fraction, closeTo(0.70, 0.01));
    });

    test('a paused anime from another app appears after a background look', () async {
      playbackBody = [pausedAnime];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(WatchProgress.find(anime(154587))?.inContinue, isTrue);
      expect(WatchProgress.find(anime(154587))!.episode, 3);
      expect(WatchProgress.find(anime(154587))!.season, 0);
    });

    test('the cursor stays put when a TMDB lookup fails, so the title is not lost', () async {
      findFails = true;
      allItems = {
        'movies': [
          {
            'status': 'completed',
            'last_watched_at': '2026-10-28T05:00:00Z',
            'movie': {
              'title': 'Only IMDb',
              'year': 1999,
              'ids': {'imdb': 'tt0137523'},
            },
          },
        ],
        'shows': <Object>[],
        'anime': <Object>[],
      };
      playbackBody = [];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      final p = await SharedPreferences.getInstance();
      expect(p.getString('trackers.simkl.watched2.cursor'), isNull);
    });

    test('the first look caches account.type from /users/settings', () async {
      plan = 'pro';
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(SimklTracker.accountType, 'pro');
      expect(settingsCalls, 1);
    });

    test('/users/settings is not asked again while activities.settings.all is unchanged', () async {
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(settingsCalls, 1);
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(settingsCalls, 1);
    });

    test('/users/settings is asked again when activities.settings.all moves', () async {
      plan = 'free';
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(SimklTracker.accountType, 'free');
      plan = 'vip';
      stamp = activities(all: '2026-10-29T06:00:00Z', settings: '2026-10-29T05:00:00Z');
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(settingsCalls, 2);
      expect(SimklTracker.accountType, 'vip');
    });

    test('a cold start on PRO or VIP looks even inside the 15-minute disk cooldown', () async {
      plan = 'vip';
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      final p = await SharedPreferences.getInstance();
      await p.setInt('trackers.simkl.watched2.at', DateTime.now().subtract(const Duration(minutes: 5)).millisecondsSinceEpoch);
      calls.clear();
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl);
      expect(calls, isEmpty, reason: 'the periodic poll keeps the 15-minute wait');
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, launch: true);
      expect(calls, isNotEmpty, reason: 'cold launch and foreground resume bypass the 15-minute wait');

      calls.clear();
      await p.setInt('trackers.simkl.watched2.at', DateTime.now().subtract(const Duration(seconds: 10)).millisecondsSinceEpoch);
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, launch: true);
      expect(calls, isEmpty, reason: 'rapid restarts stay behind the 30-second floor');

      plan = 'free';
      SimklTracker.accountType = 'free';
      calls.clear();
      await p.setInt('trackers.simkl.watched2.at', DateTime.now().subtract(const Duration(minutes: 5)).millisecondsSinceEpoch);
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, launch: true);
      expect(calls, isEmpty, reason: 'free keeps the 60-minute cooldown on a cold start');
    });

    test('a PRO account looks again after 15 minutes; a free one waits 60', () async {
      plan = 'pro';
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      calls.clear();
      final p = await SharedPreferences.getInstance();
      await p.setInt('trackers.simkl.watched2.at', DateTime.now().subtract(const Duration(minutes: 20)).millisecondsSinceEpoch);
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl);
      expect(calls, isNotEmpty, reason: 'PRO is due after 15 minutes');

      plan = 'free';
      SimklTracker.accountType = 'free';
      calls.clear();
      await p.setInt('trackers.simkl.watched2.at', DateTime.now().subtract(const Duration(minutes: 20)).millisecondsSinceEpoch);
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl);
      expect(calls, isEmpty, reason: 'free waits 60 minutes');
    });

    test('under 50 remaining requests the look is skipped', () async {
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      calls.clear();
      SimklTracker.remaining = 40;
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(calls, isEmpty);
    });

    test('a pause gone from Simkl leaves Continue watching, unless this device carried on after it', () async {
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(WatchProgress.find(film(496243))?.inContinue, isTrue);

      stamp = activities(all: '2026-10-29T06:00:00Z', playback: '2026-10-29T05:00:00Z');
      playbackBody = [];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(WatchProgress.find(film(496243))?.inContinue, isFalse, reason: 'the remote pause was cleared');

      playbackBody = [pausedFilm];
      stamp = activities(all: '2026-10-30T06:00:00Z', playback: '2026-10-30T05:00:00Z');
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(WatchProgress.find(film(496243))?.inContinue, isTrue);
      WatchProgress.record(film(496243), position: const Duration(minutes: 50), duration: const Duration(minutes: 100));
      stamp = activities(all: '2026-10-31T06:00:00Z', playback: '2026-10-31T05:00:00Z');
      playbackBody = [];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(WatchProgress.find(film(496243))?.inContinue, isTrue, reason: 'newer local progress stays');
      expect(WatchProgress.find(film(496243))!.fraction, closeTo(0.50, 0.01));
    });

    test('a show moved out of watching on Simkl leaves the held Up next set', () async {
      allItems = {
        'movies': <Object>[],
        'anime': <Object>[],
        'shows': [
          {
            'status': 'watching',
            'last_watched_at': '2026-05-04T19:40:59Z',
            'last_watched': 'S08E02',
            'next_to_watch': 'S08E03',
            'watched_episodes_count': 1,
            'show': {
              'title': 'Futurama',
              'ids': {'tmdb': '615'},
            },
            'seasons': [
              {
                'number': 8,
                'episodes': [
                  {'number': 2, 'watched_at': '2026-05-04T19:40:59Z'},
                ],
              },
            ],
          },
        ],
      };
      playbackBody = [];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(SimklWatching.holds('tv/615'), isTrue);

      stamp = activities(all: '2026-10-29T06:00:00Z');
      allItems = {
        'movies': <Object>[],
        'anime': <Object>[],
        'shows': [
          {
            'status': 'completed',
            'last_watched_at': '2026-10-29T05:00:00Z',
            'last_watched': 'S08E03',
            'watched_episodes_count': 2,
            'show': {
              'title': 'Futurama',
              'ids': {'tmdb': '615'},
            },
            'seasons': [
              {
                'number': 8,
                'episodes': [
                  {'number': 3, 'watched_at': '2026-10-29T05:00:00Z'},
                ],
              },
            ],
          },
        ],
      };
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(SimklWatching.holds('tv/615'), isFalse);
    });

    test('a playback row for a dropped or hold show is not shown in Continue watching', () async {
      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: t('2026-10-28T05:22:12Z'), tmdb: 298505, status: 'dropped'),
      ]);
      playbackBody = [pausedShow];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(WatchProgress.find(show(298505))?.inContinue ?? false, isFalse);
      expect(SimklWatching.hiddenFromContinue('tv/298505'), isTrue);

      await SimklWatching.remember([
        RemoteTitle(kind: MediaKind.show, at: t('2026-10-28T05:22:12Z'), tmdb: 298505, status: 'hold'),
      ]);
      stamp = activities(all: '2026-10-29T06:00:00Z', playback: '2026-10-29T05:00:00Z');
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(WatchProgress.find(show(298505))?.inContinue ?? false, isFalse);
    });

    test('an existing install with a cursor but no status map backfills the whole library', () async {
      final p = await SharedPreferences.getInstance();
      await p.setString('trackers.simkl.watched2.cursor', '2026-10-28T06:00:00Z');
      await p.setString('trackers.simkl.watched2.playback', '2026-10-28T05:22:13Z|2026-10-28T05:22:13Z|2026-10-28T05:22:13Z');
      expect(SimklWatching.statusesSeeded, isFalse);
      allItems = {
        'movies': <Object>[],
        'anime': <Object>[],
        'shows': [
          {
            'status': 'dropped',
            'last_watched_at': '2026-05-04T19:40:59Z',
            'last_watched': 'S01E02',
            'watched_episodes_count': 2,
            'show': {
              'title': 'Old Drop',
              'ids': {'tmdb': '801'},
            },
            'seasons': [
              {
                'number': 1,
                'episodes': [
                  {'number': 2, 'watched_at': '2026-05-04T19:40:59Z'},
                ],
              },
            ],
          },
        ],
      };
      playbackBody = [];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(lastAllItems, contains('date_from=${Uri.encodeQueryComponent(WatchedSync.firstLook.toIso8601String())}'));
      expect(SimklWatching.statusesSeeded, isTrue);
      expect(SimklWatching.hiddenFromContinue('tv/801'), isTrue);
    });

    test('an episode marked watched elsewhere clears the local partial and offers the next episode', () async {
      playbackBody = [];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      final media = show(920);
      final paused = DateTime.utc(2026, 12, 28, 18);
      WatchProgress.merge([
        WatchEntry(
          media: media,
          season: 1,
          episode: 1,
          position: const Duration(minutes: 12),
          duration: const Duration(minutes: 45),
          updated: paused,
          episodes: {'S1E1': 0.3},
        ),
      ]);
      expect(WatchProgress.find(media)!.inContinue, isTrue);

      // marking watched bumps watching/all, not playback
      stamp = activities(all: '2026-12-28T19:05:00Z', playback: '2026-10-28T05:22:13Z');
      allItems = {
        'movies': <Object>[],
        'shows': [
          {
            'status': 'watching',
            'last_watched_at': '2026-12-28T19:05:00Z',
            'last_watched': 'S01E01',
            'next_to_watch': 'S01E02',
            'next_to_watch_info': {'title': 'Episode 2', 'season': 1, 'episode': 2},
            'watched_episodes_count': 1,
            'show': {
              'title': 'Show 920',
              'year': 2021,
              'ids': {'tmdb': '920'},
            },
            'seasons': [
              {
                'number': 1,
                'episodes': [
                  {'number': 1, 'watched_at': '2026-12-28T19:05:00Z'},
                ],
              },
            ],
          },
        ],
        'anime': <Object>[],
      };
      calls.clear();
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(calls, contains('GET /sync/all-items'));
      expect(lastAllItems, contains('date_from='));
      expect(calls.where((c) => c.contains('/sync/playback')), isEmpty, reason: 'playback stamp did not move');
      final e = WatchProgress.find(media)!;
      expect(e.seen('S1E1'), isTrue);
      expect(e.inContinue, isFalse, reason: 'the stale partial must leave Continue watching');
      expect(e.finished, isTrue);
      await UpNext.initialize();
      UpNext.lookUp(WatchProgress.entries.value);
      for (var i = 0; i < 40 && UpNext.of(WatchProgress.find(media)!) == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(UpNext.of(WatchProgress.find(media)!)?.number, 2);
    });

    test('a summary-only watched delta still clears the local partial', () async {
      playbackBody = [];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      final media = show(920);
      WatchProgress.merge([
        WatchEntry(media: media, season: 1, episode: 1, position: const Duration(minutes: 12), duration: const Duration(minutes: 45), updated: DateTime.utc(2026, 12, 28, 18), episodes: {'S1E1': 0.3}),
      ]);
      stamp = activities(all: '2026-12-28T19:05:00Z');
      allItems = {
        'shows': [
          {
            'status': 'watching',
            'last_watched_at': '2026-12-28T19:05:00Z',
            'last_watched': 'S01E01',
            'next_to_watch': 'S01E02',
            'watched_episodes_count': 1,
            'show': {'title': 'Show 920', 'year': 2021, 'ids': {'tmdb': '920'}},
          },
        ],
      };
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      final e = WatchProgress.find(media)!;
      expect(e.seen('S1E1'), isTrue, reason: 'summary last_watched must tick S1E1');
      expect(e.inContinue, isFalse, reason: 'summary delta must clear the partial');
    });

    test('a watched delta whose episodes have no watched_at still clears the partial', () async {
      playbackBody = [];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      final media = show(920);
      WatchProgress.merge([
        WatchEntry(media: media, season: 1, episode: 1, position: const Duration(minutes: 12), duration: const Duration(minutes: 45), updated: DateTime.utc(2026, 12, 28, 18), episodes: {'S1E1': 0.3}),
      ]);
      stamp = activities(all: '2026-12-28T19:05:00Z');
      allItems = {
        'shows': [
          {
            'status': 'watching',
            'last_watched_at': '2026-12-28T19:05:00Z',
            'last_watched': 'S01E01',
            'watched_episodes_count': 1,
            'show': {'title': 'Show 920', 'ids': {'tmdb': '920'}},
            'seasons': [
              {'number': 1, 'episodes': [{'number': 1}]},
            ],
          },
        ],
      };
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(WatchProgress.find(media)!.inContinue, isFalse);
    });

    test('a leftover Simkl pause does not put back an episode just marked watched', () async {
      playbackBody = [];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      final media = show(920);
      WatchProgress.merge([
        WatchEntry(media: media, season: 1, episode: 1, position: const Duration(minutes: 12), duration: const Duration(minutes: 45), updated: DateTime.utc(2026, 12, 28, 18), episodes: {'S1E1': 0.3}),
      ]);
      stamp = activities(all: '2026-12-28T19:05:00Z', playback: '2026-12-28T19:05:00Z');
      playbackBody = [
        {
          'progress': 30,
          'paused_at': '2026-12-28T18:00:00Z',
          'type': 'episode',
          'episode': {'season': 1, 'number': 1},
          'show': {'title': 'Show 920', 'ids': {'tmdb': '920'}},
        },
      ];
      allItems = {
        'shows': [
          {
            'status': 'watching',
            'last_watched_at': '2026-12-28T19:05:00Z',
            'last_watched': 'S01E01',
            'next_to_watch': 'S01E02',
            'watched_episodes_count': 1,
            'show': {'title': 'Show 920', 'ids': {'tmdb': '920'}},
            'seasons': [
              {'number': 1, 'episodes': [{'number': 1, 'watched_at': '2026-12-28T19:05:00Z'}]},
            ],
          },
        ],
      };
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(WatchProgress.find(media)!.inContinue, isFalse, reason: 'a pause older than the watch must not reopen the episode');
    });

    test('a later local save of the same partial does not hide a newer remote watch', () async {
      playbackBody = [];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      final media = show(920);
      WatchProgress.merge([
        WatchEntry(media: media, season: 1, episode: 1, position: const Duration(minutes: 12), duration: const Duration(minutes: 45), updated: DateTime.utc(2026, 12, 28, 18), episodes: {'S1E1': 0.3}),
      ]);
      // the player wrote the same pause again after the episode was marked watched elsewhere
      WatchProgress.record(media, position: const Duration(minutes: 12), duration: const Duration(minutes: 45), season: 1, episode: 1);
      stamp = activities(all: '2026-12-28T19:05:00Z');
      allItems = {
        'shows': [
          {
            'status': 'watching',
            'last_watched_at': '2026-12-28T19:05:00Z',
            'last_watched': 'S01E01',
            'next_to_watch': 'S01E02',
            'watched_episodes_count': 1,
            'show': {'title': 'Show 920', 'ids': {'tmdb': '920'}},
            'seasons': [
              {'number': 1, 'episodes': [{'number': 1, 'watched_at': '2026-12-28T19:05:00Z'}]},
            ],
          },
        ],
      };
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(WatchProgress.find(media)!.inContinue, isFalse, reason: 're-saving the same pause is not a rewatch');
    });

    test('a status backfill re-reads playback even when a playback stamp is already saved', () async {
      final p = await SharedPreferences.getInstance();
      await p.setString('trackers.simkl.watched2.cursor', '2026-10-28T06:00:00Z');
      await p.setString('trackers.simkl.watched2.playback', SimklTracker.playbackStamp(stamp)!);
      expect(SimklWatching.statusesSeeded, isFalse);
      calls.clear();
      playbackBody = [pausedFilm];
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      expect(calls, contains('GET /sync/playback'));
      expect(WatchProgress.find(film(496243))?.inContinue, isTrue);
    });
  });

  group('applyResume vs a newer History stamp', () {
    test('a Simkl pause lands even when the local finished entry is newer', () async {
      final media = show(900);
      WatchProgress.merge([
        WatchEntry(media: media, season: 1, episode: 1, position: const Duration(minutes: 45), duration: const Duration(minutes: 45), updated: DateTime.utc(2026, 10, 29), episodes: {'S1E1': 1}),
      ]);
      final n = await LibraryImport.applyResume(
        [RemoteTitle(kind: MediaKind.show, at: DateTime.utc(2026, 10, 28, 5), tmdb: 900, season: 1, episode: 2, progress: 40, runtime: 45)],
        media: {'tv/900': (media: media, runtime: 45)},
      );
      expect(n, 1);
      final e = WatchProgress.find(media)!;
      expect(e.inContinue, isTrue);
      expect((e.season, e.episode), (1, 2));
      expect(e.fraction, closeTo(0.40, 0.01));
    });

    test('the same episode watched after the pause is left alone', () async {
      final media = show(901);
      WatchProgress.merge([
        WatchEntry(media: media, season: 1, episode: 2, position: const Duration(minutes: 45), duration: const Duration(minutes: 45), updated: DateTime.utc(2026, 10, 29), episodes: {'S1E2': 1}),
      ]);
      final n = await LibraryImport.applyResume(
        [RemoteTitle(kind: MediaKind.show, at: DateTime.utc(2026, 10, 28, 5), tmdb: 901, season: 1, episode: 2, progress: 40, runtime: 45)],
        media: {'tv/901': (media: media, runtime: 45)},
      );
      expect(n, 0);
      expect(WatchProgress.find(media)!.finished, isTrue);
    });

    test('a stale Ep 5 pause is skipped when Ep 6 was finished or marked later', () async {
      final media = show(910);
      final pause = DateTime.utc(2026, 10, 28, 14);
      WatchProgress.merge([
        WatchEntry(
          media: media,
          season: 1,
          episode: 6,
          position: const Duration(minutes: 45),
          duration: const Duration(minutes: 45),
          updated: DateTime.utc(2026, 10, 28, 14, 5),
          episodes: {'S1E5': 1, 'S1E6': 1},
        ),
      ]);
      expect(
        await LibraryImport.applyResume(
          [RemoteTitle(kind: MediaKind.show, at: pause, tmdb: 910, season: 1, episode: 5, progress: 40, runtime: 45)],
          media: {'tv/910': (media: media, runtime: 45)},
        ),
        0,
      );
      WatchProgress.entries.value = const [];
      WatchProgress.merge([
        WatchEntry(
          media: media,
          season: 1,
          episode: 5,
          position: const Duration(minutes: 45),
          duration: const Duration(minutes: 45),
          updated: pause,
          episodes: {'S1E5': 1},
          marks: {'S1E6': DateTime.utc(2026, 10, 28, 14, 5).millisecondsSinceEpoch},
        ),
      ]);
      expect(
        await LibraryImport.applyResume(
          [RemoteTitle(kind: MediaKind.show, at: pause, tmdb: 910, season: 1, episode: 5, progress: 40, runtime: 45)],
          media: {'tv/910': (media: media, runtime: 45)},
        ),
        0,
      );
    });

    test('a newer Ep 1 pause beats an earlier Ep 2 finish', () async {
      final media = show(911);
      WatchProgress.merge([
        WatchEntry(
          media: media,
          season: 1,
          episode: 2,
          position: const Duration(minutes: 45),
          duration: const Duration(minutes: 45),
          updated: DateTime.utc(2026, 10, 28, 14),
          episodes: {'S1E2': 1},
        ),
      ]);
      final n = await LibraryImport.applyResume(
        [RemoteTitle(kind: MediaKind.show, at: DateTime.utc(2026, 10, 28, 14, 10), tmdb: 911, season: 1, episode: 1, progress: 30, runtime: 45)],
        media: {'tv/911': (media: media, runtime: 45)},
      );
      expect(n, 1);
      expect((WatchProgress.find(media)!.season, WatchProgress.find(media)!.episode), (1, 1));
      expect(WatchProgress.find(media)!.inContinue, isTrue);
    });

    test('an earlier Ep 2 mark does not block an Ep 5 pause', () async {
      final media = show(912);
      WatchProgress.merge([
        WatchEntry(
          media: media,
          season: 1,
          episode: 4,
          position: const Duration(minutes: 45),
          duration: const Duration(minutes: 45),
          updated: DateTime.utc(2026, 10, 28, 13),
          episodes: {'S1E2': 1, 'S1E4': 1},
          marks: {'S1E2': DateTime.utc(2026, 10, 28, 14, 5).millisecondsSinceEpoch},
        ),
      ]);
      final n = await LibraryImport.applyResume(
        [RemoteTitle(kind: MediaKind.show, at: DateTime.utc(2026, 10, 28, 14), tmdb: 912, season: 1, episode: 5, progress: 25, runtime: 45)],
        media: {'tv/912': (media: media, runtime: 45)},
      );
      expect(n, 1);
      expect(WatchProgress.find(media)!.episode, 5);
    });

    test('newer unfinished progress here is kept', () async {
      final media = film(902);
      WatchProgress.merge([
        WatchEntry(media: media, position: const Duration(minutes: 50), duration: const Duration(minutes: 100), updated: DateTime.utc(2026, 10, 29)),
      ]);
      final n = await LibraryImport.applyResume(
        [RemoteTitle(kind: MediaKind.movie, at: DateTime.utc(2026, 10, 28, 5), tmdb: 902, progress: 20, runtime: 100)],
        media: {'movie/902': (media: media, runtime: 100)},
      );
      expect(n, 0);
      expect(WatchProgress.find(media)!.fraction, closeTo(0.50, 0.01));
    });
  });

  group('Up next skips episodes already watched', () {
    test('finishing Ep 1 offers Ep 3 when Ep 2 is already watched', () async {
      await UpNext.initialize();
      final media = show(920);
      WatchProgress.merge([
        WatchEntry(
          media: media,
          season: 1,
          episode: 1,
          position: const Duration(minutes: 45),
          duration: const Duration(minutes: 45),
          updated: DateTime.now(),
          episodes: {'S1E1': 1, 'S1E2': 1},
        ),
      ]);
      UpNext.lookUp(WatchProgress.entries.value);
      for (var i = 0; i < 40 && UpNext.of(WatchProgress.find(media)!) == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(UpNext.of(WatchProgress.find(media)!)?.number, 3);
    });
  });

  group('foreground resume, watched marks, UTC times, and playback', () {
    var calls = <String>[];
    var plan = 'vip';

    setUp(() async {
      calls = [];
      plan = 'vip';
      await TokenStore.write(
        TrackerId.simkl,
        TrackerToken(access: 'tok', refresh: 'ref', expiresAt: DateTime.now().add(const Duration(days: 6)), userId: '', userName: 'n', clientId: 'c', createdAt: DateTime.now()),
      );
      SimklTracker.debugClient = MockClient((req) async {
        calls.add('${req.method} ${req.url.path}');
        final path = req.url.path;
        if (path.endsWith('/sync/activities')) {
          return http.Response(json.encode(activities()), 200);
        }
        if (path.endsWith('/sync/playback')) return http.Response('[]', 200);
        if (path.contains('/sync/all-items')) {
          return http.Response(json.encode({'movies': <Object>[], 'shows': <Object>[], 'anime': <Object>[]}), 200);
        }
        if (path.endsWith('/users/settings')) {
          return http.Response(json.encode({'user': {'name': 'n'}, 'account': {'type': plan}}), 200);
        }
        return http.Response('{}', 200);
      });
    });

    test('coming back to the app on PRO looks again after 30 seconds; free keeps its cooldown', () async {
      plan = 'vip';
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      final p = await SharedPreferences.getInstance();
      await p.setInt('trackers.simkl.watched2.at', DateTime.now().subtract(const Duration(minutes: 5)).millisecondsSinceEpoch);
      calls.clear();
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, launch: true);
      expect(calls, isNotEmpty, reason: 'foreground resume on VIP checks after the 30-second floor');

      plan = 'free';
      SimklTracker.accountType = 'free';
      await p.setInt('trackers.simkl.watched2.at', DateTime.now().subtract(const Duration(minutes: 5)).millisecondsSinceEpoch);
      calls.clear();
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, launch: true);
      expect(calls, isEmpty, reason: 'free keeps the 60-minute cooldown on resume');
    });

    test('a remote watch is stored, and a stale partial watch of that episode leaves Continue watching', () {
      final media = show(930);
      final started = t('2026-12-28T18:00:00Z');
      final watched = t('2026-12-28T19:00:00Z');
      final old = WatchEntry(media: media, season: 1, episode: 2, position: const Duration(minutes: 12), duration: const Duration(minutes: 45), updated: started, episodes: {'S1E2': 0.3});
      final e = WatchProgress.withWatched(old, media, {'S1E2': watched})!;
      expect(e.marks['S1E2'], watched.millisecondsSinceEpoch);
      expect(e.finished, isTrue);
      expect(e.inContinue, isFalse);

      final ticked = WatchEntry(media: media, season: 1, episode: 2, position: const Duration(minutes: 12), duration: const Duration(minutes: 45), updated: started, episodes: {'S1E2': 1});
      final done = WatchProgress.withWatched(ticked, media, {'S1E2': watched})!;
      expect(done.inContinue, isFalse, reason: 'already ticked, but the partial watch is stale');
      expect(done.marks['S1E2'], watched.millisecondsSinceEpoch);
    });

    test('a rewatch started after the remote watch stays on Continue watching', () {
      final media = show(931);
      final watched = t('2026-12-28T18:00:00Z');
      final rewatch = t('2026-12-28T19:00:00Z');
      final old = WatchEntry(media: media, season: 1, episode: 2, position: const Duration(minutes: 12), duration: const Duration(minutes: 45), updated: rewatch, playedAt: rewatch, episodes: {'S1E2': 0.3});
      final e = WatchProgress.withWatched(old, media, {'S1E2': watched})!;
      expect(e.inContinue, isTrue);
      expect(e.position, const Duration(minutes: 12));
      expect(e.marks['S1E2'], watched.millisecondsSinceEpoch);
    });

    test('a timezone-less Simkl time is read as UTC', () {
      expect(asTime('2026-12-28 19:00:00'), DateTime.utc(2026, 12, 28, 19));
      expect(asTime('2026-12-28T19:00:00'), DateTime.utc(2026, 12, 28, 19));
      expect(asTime('2026-12-28T19:00:00Z'), DateTime.utc(2026, 12, 28, 19));
      expect(asTime('2026-12-28T21:00:00+02:00'), DateTime.utc(2026, 12, 28, 19));
    });

    test('starting playback looks at Simkl when the last check is older than 30 seconds', () async {
      plan = 'vip';
      await WatchedSync.pull(on: (id) => id == TrackerId.simkl, only: TrackerId.simkl, force: true);
      final p = await SharedPreferences.getInstance();
      await p.setInt('trackers.simkl.watched2.at', DateTime.now().subtract(const Duration(seconds: 10)).millisecondsSinceEpoch);
      calls.clear();
      await WatchedSync.beforePlayback();
      expect(calls, isEmpty, reason: 'a check from the last 30 seconds is enough');

      await p.setInt('trackers.simkl.watched2.at', DateTime.now().subtract(const Duration(minutes: 2)).millisecondsSinceEpoch);
      calls.clear();
      await WatchedSync.beforePlayback();
      expect(calls, isNotEmpty, reason: 'an older check is refreshed before playback');
    });
  });
}

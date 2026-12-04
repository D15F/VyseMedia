import 'dart:math' as math;

import 'tmdb.dart';

/// A random episode that is out, for a show's "Random episode": every one out has the same
/// chance, whichever season it is in. A season is picked by how many episodes it has, then a
/// place in its list; a place whose episode isn't out (a season still airing lists the ones to
/// come) is picked again, so an airing season gets no more than its share. [seasons] are the
/// ones to pick from (specials left out by the caller), [episodes] a season's list and [out]
/// whether one of them has aired. Null when no season has any out.
Future<(Season, T)?> randomEpisode<T>(
  List<Season> seasons,
  Future<List<T>> Function(int season) episodes,
  bool Function(T episode) out, {
  math.Random? random,
}) async {
  final rng = random ?? math.Random();
  final left = [for (final s in seasons) if (s.episodes > 0) s];
  final lists = <int, List<T>>{};
  for (var tries = 0; tries < 24 && left.isNotEmpty; tries++) {
    final total = left.fold<int>(0, (n, s) => n + s.episodes);
    var at = rng.nextInt(total);
    var season = left.last;
    for (final s in left) {
      if (at < s.episodes) {
        season = s;
        break;
      }
      at -= s.episodes;
    }
    final l = lists[season.number] ??= await episodes(season.number);
    if (!l.any(out)) {
      left.remove(season); // nothing out in it: never picked again
      continue;
    }
    final e = l[rng.nextInt(l.length)];
    if (out(e)) return (season, e);
  }
  // (unlucky every time: any episode out, of a season that has one)
  for (final s in left..shuffle(rng)) {
    final aired = [for (final e in lists[s.number] ??= await episodes(s.number)) if (out(e)) e];
    if (aired.isNotEmpty) return (s, aired[rng.nextInt(aired.length)]);
  }
  return null;
}

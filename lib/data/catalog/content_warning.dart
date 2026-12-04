// The content warning the player shows for a few seconds when a film or an episode starts (the
// user's ask, 2026-12-04: "like the netflix style thing that shows on the top left"): the age
// rating, and what is in it (violence, language, nudity, alcohol and drugs) with how much.
//
// TMDB gives the rating (US first) and the title's keywords; there is no per-title severity to
// read, so how much is worked out from the two: a keyword says a thing is in it, the rating
// says how strong it can be. IMDb's parents guide has real votes but turns apps away.

import 'tmdb.dart';

enum WarningLevel {
  mild,
  moderate,
  severe;

  String get label => name;
}

enum WarningKind {
  violence('VIOLENCE'),
  profanity('PROFANITY'),
  nudity('NUDITY'),
  drugs('ALCOHOL/DRUGS'),
  fear('FRIGHTENING');

  const WarningKind(this.label);
  final String label;
}

/// A title's rating and what is in it, strongest first.
class ContentWarning {
  const ContentWarning({this.rating, this.items = const []});
  final String? rating;
  final List<(WarningKind, WarningLevel)> items;

  bool get isEmpty => (rating == null || rating!.isEmpty) && items.isEmpty;

  static final _cache = <String, Future<ContentWarning?>>{};

  /// [m]'s warning (a TMDB film or show; null for anything else, or when TMDB has nothing).
  static Future<ContentWarning?> of(Media m) {
    if (m.anime || m.isAddon || m.id <= 0) return Future.value();
    final key = '${m.isTv ? 'tv' : 'movie'}/${m.id}';
    return _cache.putIfAbsent(key, () async {
      try {
        final j = await Tmdb.get('/$key', {'append_to_response': m.isTv ? 'content_ratings,keywords' : 'release_dates,keywords'});
        final w = fromTmdb(j, tv: m.isTv);
        return w.isEmpty ? null : w;
      } catch (_) {
        _cache.remove(key); // (try again next time)
        return null;
      }
    });
  }

  /// Read from a TMDB details answer with its ratings and keywords appended.
  static ContentWarning fromTmdb(Map<String, dynamic> j, {required bool tv}) {
    String? rating;
    final descriptors = <String>[];
    if (tv) {
      final all = ((j['content_ratings'] as Map?)?['results'] as List? ?? const []).cast<Map>();
      final us = all.where((r) => r['iso_3166_1'] == 'US').firstOrNull;
      rating = (us?['rating'] as String?)?.trim();
      for (final r in all) {
        descriptors.addAll(((r['descriptors'] as List?) ?? const []).whereType<String>());
      }
    } else {
      final all = ((j['release_dates'] as Map?)?['results'] as List? ?? const []).cast<Map>();
      final us = all.where((r) => r['iso_3166_1'] == 'US').firstOrNull;
      rating = ((us?['release_dates'] as List?) ?? const [])
          .cast<Map>()
          .map((d) => ((d['certification'] as String?) ?? '').trim())
          .where((c) => c.isNotEmpty)
          .firstOrNull;
      for (final r in all) {
        for (final d in ((r['release_dates'] as List?) ?? const []).cast<Map>()) {
          descriptors.addAll(((d['descriptors'] as List?) ?? const []).whereType<String>());
        }
      }
    }
    final kw = (j['keywords'] as Map?) ?? const {};
    final words = [
      for (final k in ((kw['keywords'] ?? kw['results']) as List? ?? const []).cast<Map>()) ((k['name'] as String?) ?? '').toLowerCase(),
      for (final d in descriptors) d.toLowerCase(),
      for (final g in ((j['genres'] as List?) ?? const []).cast<Map>()) ((g['name'] as String?) ?? '').toLowerCase(),
    ];
    if (rating != null && (rating.isEmpty || rating == 'NR')) rating = null;
    return ContentWarning(rating: rating, items: judge(words, rating));
  }

  /// What [words] (keywords, rating descriptors, genres) say is in a title rated [rating].
  static List<(WarningKind, WarningLevel)> judge(List<String> words, String? rating) {
    final tier = ratingTier(rating);
    final out = <(WarningKind, WarningLevel)>[];
    for (final kind in WarningKind.values) {
      final strong = _has(words, _strong[kind]!);
      final some = strong || _has(words, _some[kind]!);
      if (!some) continue;
      final level = switch (tier) {
        0 || 1 => WarningLevel.mild,
        2 => strong ? WarningLevel.moderate : WarningLevel.mild,
        3 => strong ? WarningLevel.severe : WarningLevel.moderate,
        4 => WarningLevel.severe,
        _ => strong ? WarningLevel.moderate : WarningLevel.mild, // (no rating: not more than that)
      };
      out.add((kind, level));
    }
    // a rating for adults with nothing said: its language, at least, is strong
    if (tier != null && tier >= 3 && !out.any((e) => e.$1 == WarningKind.profanity)) out.add((WarningKind.profanity, WarningLevel.moderate));
    out.sort((a, b) => b.$2.index.compareTo(a.$2.index));
    return out;
  }

  static bool _has(List<String> words, List<String> terms) {
    for (final w in words) {
      for (final t in terms) {
        if (w == t || RegExp('\\b${RegExp.escape(t)}\\b').hasMatch(w)) return true;
      }
    }
    return false;
  }

  /// How strong [rating] lets a title be: 0 all ages, 1 parental guidance, 2 teens, 3 adults,
  /// 4 adults only; null when it isn't known.
  static int? ratingTier(String? rating) {
    final c = (rating ?? '').trim().toUpperCase().replaceAll(' ', '');
    if (c.isEmpty || c == 'NR' || c == 'UNRATED') return null;
    const tiers = {
      'G': 0, 'TV-Y': 0, 'TV-G': 0, 'U': 0, '0': 0, 'AL': 0,
      'PG': 1, 'TV-Y7': 1, 'TV-Y7-FV': 1, 'TV-PG': 1, '6': 1, '7': 1,
      'PG-13': 2, 'TV-14': 2, '12': 2, '12A': 2, '13': 2, '14': 2, '13+': 2, '14+': 2,
      'R': 3, 'TV-MA': 3, '15': 3, '16': 3, '16+': 3, '18': 3, '18+': 3, 'MA15+': 3, 'M18': 3,
      'NC-17': 4, 'X': 4, 'R18+': 4,
    };
    return tiers[c];
  }

  static const _strong = {
    WarningKind.violence: ['gore', 'torture', 'graphic violence', 'brutal violence', 'extreme violence', 'massacre', 'slasher', 'decapitation', 'dismemberment', 'cannibalism', 'splatter', 'sadism', 'body horror', 'violent'],
    WarningKind.profanity: ['strong language', 'profanity', 'vulgarity', 'foul language', 'explicit language', 'swearing'],
    WarningKind.nudity: ['nudity', 'full frontal nudity', 'explicit sex', 'sex scene', 'sexual content', 'graphic sex', 'erotic', 'erotica', 'pornography', 'orgy'],
    WarningKind.drugs: ['drug addiction', 'drug abuse', 'heroin', 'cocaine', 'methamphetamine', 'crystal meth', 'meth lab', 'overdose', 'drug lord', 'drug cartel', 'drug trafficking'],
    WarningKind.fear: ['gore', 'body horror', 'possession', 'demonic possession', 'exorcism', 'jump scare'],
  };

  static const _some = {
    WarningKind.violence: ['violence', 'murder', 'blood', 'shootout', 'gunfight', 'assassin', 'assassination', 'hitman', 'serial killer', 'war', 'battle', 'combat', 'fight', 'martial arts', 'revenge', 'zombie', 'vampire', 'gang', 'gangster', 'mafia', 'cartel', 'terrorism', 'kidnapping', 'killer', 'crime', 'action', 'war'],
    WarningKind.profanity: ['language', 'crude humor', 'dark comedy', 'raunchy', 'stand-up comedy', 'gangster', 'mafia', 'cartel', 'prison'],
    WarningKind.nudity: ['sex', 'sexuality', 'seduction', 'affair', 'infidelity', 'prostitution', 'prostitute', 'stripper', 'strip club', 'brothel', 'one-night stand', 'sexual humor'],
    WarningKind.drugs: ['drugs', 'drug', 'drug dealer', 'drug use', 'marijuana', 'cannabis', 'alcohol', 'alcoholism', 'alcoholic', 'drinking', 'drunk', 'smoking', 'addiction', 'rehab', 'party'],
    WarningKind.fear: ['horror', 'supernatural horror', 'haunted house', 'ghost', 'demon', 'monster', 'creature', 'psychological horror'],
  };
}

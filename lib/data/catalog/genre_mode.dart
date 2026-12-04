/// How a genre narrows a list: not at all, any of (OR: a title has at least one of the genres so
/// marked), must have (AND: every one of them) or not (NOT: none of them). A genre chip moves on
/// through them in that order with each tap (OK on a remote), and back to off.
enum GenreMode {
  off,
  or,
  and,
  not;

  GenreMode get next => GenreMode.values[(index + 1) % GenreMode.values.length];
}

/// Genres picked three ways, as Discover's and the Anime tab's queries keep them: [or] any of,
/// [and] all of, [not] none of. A genre is in one of the three at most.
typedef GenreSets = ({Set<String> or, Set<String> and, Set<String> not});

GenreMode genreModeIn(GenreSets s, String name) => s.or.contains(name)
    ? GenreMode.or
    : (s.and.contains(name) ? GenreMode.and : (s.not.contains(name) ? GenreMode.not : GenreMode.off));

/// [s] with [name] moved to [mode] (and out of the other two sets).
GenreSets withGenreMode(GenreSets s, String name, GenreMode mode) {
  final or = {...s.or}..remove(name), and = {...s.and}..remove(name), not = {...s.not}..remove(name);
  switch (mode) {
    case GenreMode.or:
      or.add(name);
    case GenreMode.and:
      and.add(name);
    case GenreMode.not:
      not.add(name);
    case GenreMode.off:
      break;
  }
  return (or: or, and: and, not: not);
}

/// Whether a title whose genres are [has] passes: one of [or] (when there are any), every one of
/// [and] and none of [not]. Names on AniList, a side's ids on TMDB.
bool genresMatch<T>(Set<T> has, {Set<T> or = const {}, Set<T> and = const {}, Set<T> not = const {}}) =>
    (or.isEmpty || or.any(has.contains)) && and.every(has.contains) && !not.any(has.contains);

// Fansub blogs on Blogger's manga theme (the downloader's blogger.go): a post labelled "Series"
// (or "Seriler", "Project") is a series; its chapters are the posts labelled with its title; a
// chapter post's pictures are its pages. Read through Blogger's JSON feeds.

import '../../../models/manga/manga.dart';
import '../../../models/manga/manga_chapter.dart';
import 'manga_site.dart';

class BloggerSite extends MangaSite {
  BloggerSite(String name, String base, String lang, {super.nsfw}) : super(name: name, base: base, lang: lang);

  @override
  List<String> get lists => const ['Series'];

  String? _label;

  /// The label its series posts carry.
  Future<String> _seriesLabel() async {
    if (_label != null) return _label!;
    final j = await jsonOf('$base/feeds/posts/summary?alt=json&max-results=0');
    final labels = {for (final c in (j['feed']['category'] as List? ?? const [])) '${c['term']}'};
    for (final l in const ['Series', 'Seriler', 'Serie', 'Séries', 'Project', 'Projeto', 'Projetos', 'Todos os Projetos', 'Proyectos']) {
      if (labels.contains(l)) return _label = l;
    }
    throw const SiteError('This blog has no list of series');
  }

  static final _skip = {'series', 'seriler', 'serie', 'séries', 'project', 'projeto', 'projetos', 'chapter', 'capítulo', 'capitulo', 'فصل', 'manga', 'mangá', 'manhwa', 'manhua', 'webtoon', 'ongoing', 'completed', 'dropped', 'update', 'new', 'a-z'};

  Manga _post(Map e) {
    final link = [for (final l in (e['link'] as List? ?? const [])) if (l['rel'] == 'alternate') '${l['href']}'].firstOrNull ?? '';
    var cover = (e[r'media$thumbnail'] as Map?)?['url'] as String?;
    if (cover != null) cover = cover.replaceFirst(RegExp(r'/s\d+(-c)?/'), '/s400/').replaceFirst(RegExp(r'=s\d+(-c)?$'), '=s400');
    final html = '${(e['content'] ?? e['summary'])?[r'$t'] ?? ''}';
    if (cover == null) {
      final src = RegExp(r'<img[^>]+src="([^"]+)"').firstMatch(html)?.group(1);
      if (src != null) cover = src;
    }
    final tags = [for (final c in (e['category'] as List? ?? const [])) '${c['term']}'].where((t) => !_skip.contains(t.toLowerCase())).toList();
    return manga(link: link, title: clean('${e['title']?[r'$t'] ?? ''}'), cover: cover, tags: tags, synopsis: clean(parseHtml(html).body?.text).split('  ').first);
  }

  Future<List<Manga>> _feed(String url) async {
    final j = await jsonOf(url);
    return [for (final e in (j['feed']['entry'] as List? ?? const [])) _post(e as Map)].where((m) => m.url.isNotEmpty && m.title.isNotEmpty).toList();
  }

  @override
  Future<List<Manga>> list(String list, int page) async =>
      _feed('$base/feeds/posts/default/-/${Uri.encodeComponent(await _seriesLabel())}?alt=json&max-results=30&start-index=${(page - 1) * 30 + 1}');

  @override
  Future<List<Manga>> search(String query, int page) async => page > 1
      ? const []
      : _feed('$base/feeds/posts/default/-/${Uri.encodeComponent(await _seriesLabel())}?alt=json&max-results=30&q=${Uri.encodeQueryComponent(query)}');

  String _norm(String s) => s.toLowerCase().replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), '');

  @override
  Future<({Manga manga, List<MangaChapter> chapters})> series(Manga m) async {
    // the series post again (its labels)
    final path = Uri.parse(m.url).path;
    final page = await text(m.url);
    // (the theme's chapter list is asked for by the label its page names: clwd.run('Title'))
    final runs = RegExp(r'''\.run\(\s*['"]([^'"]+)['"]\s*\)''').allMatches(page).map((x) => x.group(1)!).toList();
    final want = _norm(m.title);
    var label = runs.lastOrNull ??
        m.tags.where((l) => _norm(l) == want).firstOrNull ??
        m.tags.where((l) => want.isNotEmpty && _norm(l).length > 3 && (_norm(l).contains(want) || want.contains(_norm(l)))).firstOrNull;
    final chapters = <MangaChapter>[];
    final seen = <String>{path};
    final seriesLabel = await _seriesLabel();
    Future<void> collect(String url) async {
      for (var start = 1; start < 3000; start += 150) {
        final j = await jsonOf('$url${url.contains('?') ? '&' : '?'}alt=json&max-results=150&start-index=$start');
        final entries = (j['feed']['entry'] as List? ?? const []).cast<Map>();
        for (final e in entries) {
          final labels = [for (final c in (e['category'] as List? ?? const [])) '${c['term']}'];
          if (labels.contains(seriesLabel)) continue;
          final p = _post(e);
          if (!seen.add(Uri.parse(p.url).path)) continue;
          // (its post's number: the theme draws a chapter's pages from its feed entry)
          final post = RegExp(r'post-(\d+)').firstMatch('${e['id']?[r'$t'] ?? ''}')?.group(1);
          chapters.add(chapter(link: post == null ? p.url : '${p.url}#post=$post', title: p.title, number: chapterNumberOf(p.title, p.url)));
        }
        if (entries.length < 150) break;
      }
    }

    if (label != null) {
      await collect('$base/feeds/posts/default/-/${Uri.encodeComponent(label)}');
    } else {
      await collect('$base/feeds/posts/default?q=${Uri.encodeQueryComponent('"${m.title}"')}');
    }
    // newest first in the feeds
    chapters.sort((a, b) => (b.number ?? -1).compareTo(a.number ?? -1));
    return (manga: m, chapters: chapters);
  }

  List<String> _pictures(String html) => {
        for (final m in RegExp(r'''<img[^>]+?src=["']([^"']+)["']''').allMatches(html))
          if (m.group(1) case final u? when !u.endsWith('.gif') && !u.endsWith('.svg') && !RegExp(r'logo|icon|avatar|banner', caseSensitive: false).hasMatch(u))
            abs(u.replaceAll('&amp;', '&')).replaceFirst(RegExp(r'/s\d+(-c)?/'), '/s0/'),
      }.toList();

  @override
  Future<List<String>> pages(String link) async {
    final post = RegExp(r'#post=(\d+)').firstMatch(link)?.group(1);
    if (post != null) {
      final j = await jsonOf('$base/feeds/posts/default/$post?alt=json');
      final l = _pictures('${j['entry']?['content']?[r'$t'] ?? ''}');
      if (l.isNotEmpty) return l;
    }
    final d = await doc(link.split('#').first);
    final body = d.querySelector('.post-body, .entry-content, #reader, article') ?? d.documentElement!;
    return {
      for (final e in body.querySelectorAll('img'))
        if (img(e, link) case final u when u.isNotEmpty && !u.endsWith('.gif') && !u.endsWith('.svg') && !RegExp(r'logo|icon|avatar|banner', caseSensitive: false).hasMatch(u)) u.replaceFirst(RegExp(r'/s\d+(-c)?/'), '/s0/'),
    }.toList();
  }
}

import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/layout.dart';
import '../../core/nav.dart';
import '../../core/theme.dart';
import '../../data/manga/aidoku/aidoku_cookies.dart';
import '../../data/manga/aidoku/aidoku_models.dart';
import '../../data/manga/aidoku/aidoku_runtime.dart' show AidokuCloudflareError;
import '../../data/manga/aidoku/aidoku_sources.dart';
import '../../data/manga/manga_folders.dart';
import '../../data/manga/manga_library.dart';
import '../../data/manga/plugin_comics.dart';
import '../../data/manga/sites/manga_site.dart';
import '../../data/manga/sites/site_comics.dart';
import '../../data/manga/sites/site_list.dart';
import '../../data/sources/addons.dart';
import '../../data/sources/plugins/js_plugins.dart' show PluginCatalog;
import '../../models/manga/manga.dart';
import '../../services/manga/manga_service.dart';
import '../../widgets/common.dart';
import 'manga_widgets.dart';
import '../../widgets/media_rows.dart';
import '../../widgets/page_scrollbar.dart';
import '../../widgets/section_chrome.dart';
import 'manga_details_page.dart';
import 'manga_library_page.dart';
import 'manga_reader_page.dart';
import 'manga_sources_page.dart';

Future<void> openManga(BuildContext context, Manga m, {String? heroTag}) =>
    Navigator.of(context).push(ShellRoute(child: MangaDetailsPage(manga: m, heroTag: heroTag)));

/// Manga tab: search, tag filters, Continue reading + Favorites shelves, then a slider for every
/// source (the built-in one, your comic plugins, every site of Sources), each one's latest; a
/// search there is a slider of each source's finds. With a [source] (a comic plugin), a [site]
/// (one of Sources) or [builtIn]: its lists (as the chips), its search, and the grid of the list
/// picked.
class MangaPage extends StatefulWidget {
  const MangaPage({super.key, this.initialTag, this.source, this.site, this.aidoku, this.builtIn = false, this.initialQuery});

  /// The built-in source on its own (its slider's See all): its tags and its endless grid.
  final bool builtIn;

  /// Opens searching for this (a search slider's See all).
  final String? initialQuery;

  /// Opens pre-filtered (tapping a tag on a details page).
  final String? initialTag;

  /// One of your comic plugins (its shelf's See all), browsed on its own.
  final ComicSource? source;

  /// One of the manga sites (Sources), browsed on its own.
  final MangaSite? site;

  /// One of your installed Aidoku extensions, browsed on its own.
  final AidokuSourceManifest? aidoku;

  @override
  State<MangaPage> createState() => _MangaPageState();
}

class _MangaPageState extends State<MangaPage> {
  final _scroll = ScrollController();
  final _text = TextEditingController();
  Timer? _debounce;

  late String? _tag = widget.initialTag;
  late String _query = widget.initialQuery?.trim() ?? '';
  final _items = <Manga>[];
  final _ids = <String>{};
  int _page = 1;
  int _generation = 0;
  bool _loading = false;
  bool _done = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    MangaFavorites.load();
    MangaFolders.load();
    MangaSites.load();
    AidokuSources.load();
    if (_query.isNotEmpty) _text.text = _query;
    _text.addListener(_onTyped);
    _scroll.addListener(() {
      if (!_home && _scroll.position.extentAfter < 900) _loadMore();
    });
    if (_home) {
      if (_query.isNotEmpty) _searchAll();
    } else {
      _loadMore();
    }
  }

  /// The Manga tab itself: every source's slider (none picked, no tag).
  bool get _home => widget.source == null && widget.site == null && widget.aidoku == null && !widget.builtIn && _tag == null;

  // ---- a search of every source: a slider of each one's finds, as they come ----

  final _found = <({_Provider p, List<Manga> items})>[];
  int _waiting = 0, _asked = 0, _searchGen = 0;

  Future<void> _searchAll() async {
    final gen = ++_searchGen;
    final q = _query;
    setState(() {
      _found.clear();
      _waiting = 0;
      _asked = 0;
    });
    final providers = [..._providers(context, searching: true)];
    // installed Aidoku extensions' searches too
    try {
      await AidokuSources.load();
      final adult = MangaSites.adult.value;
      for (final a in AidokuSources.installed.value) {
        if (adult || a.contentRating < 2) {
          providers.insert(1, _Provider.aidoku(a));
        }
      }
    } catch (_) {}
    // your comic plugins' searches too
    try {
      final plugins = await PluginComics.sources();
      for (final c in plugins) {
        if (c.search != null) providers.insert(1, _Provider.plugin(c));
      }
    } catch (_) {}
    if (!mounted || gen != _searchGen) return;
    setState(() => _waiting = _asked = providers.length);
    var next = 0;
    Future<void> worker() async {
      while (next < providers.length) {
        final p = providers[next++];
        var l = const <Manga>[];
        try {
          l = await p.search!(q).timeout(const Duration(seconds: 30));
        } catch (_) {}
        if (!mounted || gen != _searchGen) return;
        setState(() {
          _waiting--;
          if (l.isNotEmpty) _found.add((p: p, items: l));
        });
      }
    }

    await Future.wait([for (var w = 0; w < 10; w++) worker()]);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _scroll.dispose();
    _text.dispose();
    super.dispose();
  }

  void _onTyped() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 420), () => _search(_text.text));
  }

  void _search(String q) {
    q = q.trim();
    if (q == _query) return;
    _query = q;
    if (_home) {
      if (_scroll.hasClients && _scroll.offset > 0) _scroll.jumpTo(0);
      _query.isEmpty ? setState(() => _searchGen++) : _searchAll();
      return;
    }
    _restart();
  }

  void _pickTag(String? tag) {
    if (tag == _tag) return;
    _tag = tag;
    if (_query.isNotEmpty) _text.clear();
    _query = '';
    _searchGen++;
    if (_home) {
      setState(() {});
      if (_scroll.hasClients && _scroll.offset > 0) _scroll.jumpTo(0);
      return;
    }
    _restart();
  }

  void _restart() {
    _generation++;
    setState(() {
      _items.clear();
      _ids.clear();
      _page = 1;
      _done = false;
      _error = null;
      _loading = false;
    });
    if (_scroll.hasClients && _scroll.offset > 0) _scroll.jumpTo(0);
    _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loading || _done) return;
    final gen = _generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final s = widget.source;
      final site = widget.site;
      final aidoku = widget.aidoku;
      final batch = aidoku != null
          ? (_query.isNotEmpty
                ? await AidokuSources.search(aidoku, _query, page: _page)
                : await AidokuSources.browse(aidoku, listing: _aidokuList(aidoku), page: _page))
          : site != null
          ? (_query.isNotEmpty
                ? (site.searchable ? await SiteComics.search(site, _query, page: _page) : const <Manga>[])
                : await SiteComics.page(site, _siteList(site), page: _page))
          : s != null
          ? (_query.isNotEmpty
                ? (s.search == null ? const <Manga>[] : await PluginComics.page(s, s.search!, page: _page, search: _query))
                : await PluginComics.page(s, _list(s), page: _page))
          : _query.isNotEmpty
          ? await mangaService.searchManga(_query, page: _page)
          : await mangaService.getManga(page: _page, tag: _tag);
      if (!mounted || gen != _generation) return;
      setState(() {
        final fresh = batch.where((m) => _ids.add(m.id)).toList();
        _items.addAll(fresh);
        _page++;
        _done = fresh.isEmpty;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || gen != _generation) return;
      setState(() {
        _error = e;
        _loading = false;
      });
    }
  }

  /// A comic plugin's list on show: the chip picked ([_tag] holds its name), else its first.
  PluginCatalog _list(ComicSource s) => s.shelves.where((c) => c.name == _tag).firstOrNull ?? s.shelves.first;

  /// A site's list on show: the chip picked, else its first.
  String _siteList(MangaSite s) => s.lists.contains(_tag) ? _tag! : s.lists.first;

  /// An Aidoku extension's listing on show: the chip picked, else its first (or null for default).
  AidokuListing? _aidokuList(AidokuSourceManifest a) {
    if (a.listings.isEmpty) return null;
    for (final l in a.listings) {
      if (l.name == _tag) return l;
    }
    return a.listings.first;
  }

  @override
  Widget build(BuildContext context) {
    final ff = Layout.of(context);
    final phone = ff == FormFactor.phone;
    final inset = Layout.inset(context);
    final right = pageRight(context);
    final top = Layout.topChrome(context) + (phone ? 12 : 34);
    final coverW = switch (ff) {
      FormFactor.phone => 112.0,
      FormFactor.tablet => 140.0,
      FormFactor.desktop => (MediaQuery.sizeOf(context).width * .1).clamp(150.0, 190.0),
    };
    final browsing = _query.isEmpty;
    final source = widget.source;
    final site = widget.site;
    final aidoku = widget.aidoku;
    // (a comic plugin's, site's, or Aidoku extension's lists are its chips, the first picked to start with; no "All")
    final tags = aidoku != null
        ? (aidoku.listings.length > 1 ? [for (final l in aidoku.listings) l.name] : const <String>[])
        : site != null
        ? (site.lists.length > 1 ? site.lists : const <String>[])
        : source != null
        ? [for (final c in source.shelves) c.name]
        : MangaService.availableTags;
    final all = source == null && site == null && aidoku == null;
    final picked = aidoku != null
        ? _aidokuList(aidoku)?.name
        : site != null
        ? _siteList(site)
        : source != null
        ? _list(source).name
        : _tag;

    return ColoredBox(
      color: VyseColors.bg,
      child: Stack(children: [
        const Positioned(top: -220, right: -160, child: PageGlow()),
        PageScrollbar(
          controller: _scroll,
          child: CustomScrollView(controller: _scroll, slivers: [
            SliverPadding(
              padding: EdgeInsets.fromLTRB(inset, top, right, 18),
              sliver: SliverToBoxAdapter(
                child: SectionHeader(
                  title: aidoku?.name ?? site?.name ?? source?.name ?? _tag ?? (widget.builtIn ? _builtInName : 'Manga'),
                  subtitle: aidoku != null
                      ? 'Aidoku extension · ${aidoku.languages.map(languageName).join(', ')} · v${aidoku.version}'
                      : site != null
                      ? '${languageName(site.lang)} · ${site.id}'
                      : widget.builtIn && _tag == null
                      ? 'Built in · weebcentral.com'
                      : source != null
                      ? 'From ${source.addon.name}'
                      : _tag == null
                      ? 'Read series, one chapter at a time'
                      : 'Manga tagged $_tag',
                  trailing: _home && !phone
                      ? Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            PillButton(
                              label: 'Sources',
                              icon: Icons.travel_explore_rounded,
                              onTap: () => openMangaSources(context),
                            ),
                            ValueListenableBuilder<List<Manga>>(
                              valueListenable: MangaFavorites.items,
                              builder: (context, favs, _) => PillButton(
                                label: favs.isEmpty ? 'Library' : 'Library · ${favs.length}',
                                icon: Icons.collections_bookmark_rounded,
                                onTap: () => openMangaLibrary(context),
                              ),
                            ),
                          ],
                        )
                      : site != null
                      ? ValueListenableBuilder<List<String>>(
                          valueListenable: MangaSites.pinned,
                          builder: (context, pinned, _) => PillButton(
                            label: pinned.contains(site.id) ? 'Pinned' : 'Pin',
                            icon: pinned.contains(site.id) ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                            onTap: () => MangaSites.togglePin(site),
                          ),
                        )
                      : aidoku != null && aidoku.baseUrl != null
                      ? PillButton(
                          label: AidokuCookies.supportsNativeWebView ? 'WebView' : 'Cookies',
                          icon: Icons.public_rounded,
                          onTap: () => _openAidokuVerify(aidoku.baseUrl!),
                        )
                      : null,
                ),
              ),
            ),
            if (_home && phone)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(inset, 0, right, 14),
                sliver: SliverToBoxAdapter(
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      ValueListenableBuilder<List<Manga>>(
                        valueListenable: MangaFavorites.items,
                        builder: (context, favs, _) => PillButton(
                          label: favs.isEmpty ? 'Library' : 'Library · ${favs.length}',
                          icon: Icons.collections_bookmark_rounded,
                          onTap: () => openMangaLibrary(context),
                        ),
                      ),
                      PillButton(
                        label: 'Sources',
                        icon: Icons.travel_explore_rounded,
                        onTap: () => openMangaSources(context),
                      ),
                    ],
                  ),
                ),
              ),
            if (site != null ? site.searchable : (source == null || source.search != null))
            SliverPadding(
              padding: EdgeInsets.fromLTRB(inset, 0, right, 14),
              sliver: SliverToBoxAdapter(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 620),
                    child: FadeSlideIn(
                      delay: const Duration(milliseconds: 90),
                      offset: 10,
                      child: VyseSearchField(
                        controller: _text,
                        hint: 'Search manga',
                        busy: _home ? _waiting > 0 && _found.isEmpty : _loading && !browsing && _items.isEmpty,
                        onSubmit: _search,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (tags.isNotEmpty)
              SliverToBoxAdapter(
                child: SizedBox(
                  height: 34,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: EdgeInsets.only(left: inset, right: right),
                    itemCount: tags.length + (all ? 1 : 0),
                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                    itemBuilder: (_, i) => all && i == 0
                        ? FilterChipPill(label: widget.builtIn ? 'All' : 'Everything', selected: _tag == null && browsing, onTap: () => _pickTag(null))
                        : FilterChipPill(
                            label: tags[i - (all ? 1 : 0)],
                            selected: browsing && picked == tags[i - (all ? 1 : 0)],
                            onTap: () => _pickTag(tags[i - (all ? 1 : 0)]),
                          ),
                  ),
                ),
              ),
            const SliverToBoxAdapter(child: SizedBox(height: 26)),
            if (_home && browsing) ...[
              SliverToBoxAdapter(child: _ContinueShelf(coverW: coverW)),
              SliverToBoxAdapter(child: _FavoritesShelf(coverW: coverW)),
              // every source's latest, one slider each, built as you reach it
              ..._providerSliders(context, coverW),
              SliverToBoxAdapter(child: SizedBox(height: pageBottom(context))),
            ] else if (_home) ...[
              SliverList.builder(
                itemCount: _found.length,
                itemBuilder: (context, i) => _providerShelf(context, _found[i].p, coverW, found: _found[i].items),
              ),
              SliverToBoxAdapter(child: _searchFooter()),
              SliverToBoxAdapter(child: SizedBox(height: pageBottom(context))),
            ] else if (source != null || site != null || widget.builtIn && _tag == null)
              SliverToBoxAdapter(child: ShelfHeader(title: browsing ? picked ?? 'Browse' : 'Results for "$_query"'))
            else
              SliverToBoxAdapter(child: ShelfHeader(title: browsing ? 'Browse' : 'Results for "$_query"')),
            if (!_home) ...[
              SliverPadding(
                padding: EdgeInsets.fromLTRB(inset, 4, right, 0),
                sliver: _grid(coverW),
              ),
              SliverToBoxAdapter(child: _footer()),
              SliverToBoxAdapter(child: SizedBox(height: pageBottom(context))),
            ],
          ]),
        ),
      ]),
    );
  }

  static const _builtInName = 'WeebCentral';

  /// Every source, the order its sliders go in: the built-in one, your pinned sites, then the
  /// rest, English first, then each language (most sites first); 18+ ones only when shown.
  List<_Provider> _providers(BuildContext context, {bool searching = false}) {
    final adult = MangaSites.adult.value;
    final pinned = MangaSites.pinned.value;
    final langs = MangaSites.languages.map((l) => l.split('-').first).toSet().toList();
    final at = {for (final (i, s) in MangaSites.all.indexed) s.id: i};
    int rank(MangaSite s) {
      final p = pinned.indexOf(s.id);
      if (p >= 0) return p;
      final l = s.lang.split('-').first;
      return 1000 + (l == 'en' ? 0 : 1 + langs.indexOf(l)) * 1000 + at[s.id]!;
    }

    final sites = [for (final s in MangaSites.all) if ((adult || !s.nsfw) && (!searching || s.searchable)) s]..sort((a, b) => rank(a) - rank(b));
    return [
      _Provider(
        key: 'builtin',
        name: _builtInName,
        list: 'Latest',
        latest: () => mangaService.getManga(page: 1),
        search: (q) => mangaService.searchManga(q, page: 1),
        open: (q) => MangaPage(builtIn: true, initialQuery: q),
      ),
      for (final s in sites) _Provider.site(s),
    ];
  }

  List<Widget> _providerSliders(BuildContext context, double coverW) => [
        SliverToBoxAdapter(
          child: _providerShelf(context, _providers(context).first, coverW),
        ),
        SliverToBoxAdapter(child: _AidokuShelves(coverW: coverW)),
        SliverToBoxAdapter(child: _PluginShelves(coverW: coverW)),
        ValueListenableBuilder<List<String>>(
          valueListenable: MangaSites.pinned,
          builder: (context, _, _) => ValueListenableBuilder<bool>(
            valueListenable: MangaSites.adult,
            builder: (context, _, _) {
              final all = _providers(context).skip(1).toList();
              return SliverList.builder(itemCount: all.length, itemBuilder: (context, i) => _providerShelf(context, all[i], coverW));
            },
          ),
        ),
      ];

  /// [p]'s slider: its first list, or what a search [found]; ending in a card that opens it.
  Widget _providerShelf(BuildContext context, _Provider p, double coverW, {List<Manga>? found}) => Shelf<Object>(
        key: ValueKey('provider/${p.key}/${found == null ? '' : '$_searchGen/$_query'}'),
        title: found == null ? '${p.name} · ${p.list}' : 'Results from ${p.name}',
        hideOnError: true,
        load: () async {
          final l = found ?? await p.latest();
          return l.isEmpty ? const <Object>[] : <Object>[...l.take(19), p];
        },
        itemWidth: coverW,
        itemHeight: coverW * 1.5 + 38,
        itemBuilder: (context, item, _) => switch (item) {
          final Manga m => MangaCard(
            manga: m,
            heroTag: 'manga/${p.key}/${m.id}',
            onTap: () => openManga(context, m, heroTag: 'manga/${p.key}/${m.id}'),
          ),
          _ => _SeeAll(open: () => p.open(found == null ? null : _query), width: coverW, height: coverW * 1.5),
        },
      );

  Widget _searchFooter() {
    if (_waiting > 0) {
      return Padding(
        padding: const EdgeInsets.all(28),
        child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2, color: VyseColors.accent)),
          const SizedBox(width: 12),
          Flexible(
            child: Text('Searching ${_asked - _waiting} of $_asked sources…', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: VyseColors.textDim)),
          ),
        ]),
      );
    }
    if (_found.isEmpty && _asked > 0) {
      return EmptyState(icon: Icons.search_off_rounded, title: 'No results for "$_query"', body: 'None of the $_asked sources has it. Try another title.');
    }
    return const SizedBox(height: 12);
  }

  Widget _grid(double coverW) {
    if (_items.isEmpty && _loading) {
      return captionedGrid(
        maxWidth: coverW,
        aspect: 1.5,
        caption: 40,
        itemCount: 18,
        itemBuilder: (_, _) => Shimmer(child: SkeletonBox(width: coverW, height: coverW * 1.5 + 40, radius: 7)),
      );
    }
    return captionedGrid(
      maxWidth: coverW,
      aspect: 1.5,
      caption: 40,
      itemCount: _items.length,
      itemBuilder: (context, i) {
        final m = _items[i];
        final tag = 'manga/grid/${m.id}';
        return FadeSlideIn(
          key: ValueKey(m.id),
          delay: Duration(milliseconds: 25 * (i % 12)),
          offset: 10,
          child: MangaCard(manga: m, heroTag: tag, onTap: () => openManga(context, m, heroTag: tag)),
        );
      },
    );
  }

  Future<void> _openAidokuVerify(String url) async {
    if (AidokuCookies.supportsNativeWebView) {
      final session = await AidokuCookies.openNativeWebView(url);
      if (session != null && mounted) _restart();
      return;
    }
    await AidokuCookies.load();
    if (!mounted) return;
    final uri = Uri.tryParse(url);
    final existing = uri != null ? AidokuCookies.forUri(uri) : null;
    final cookieCtrl = TextEditingController(text: existing?.cookies ?? '');
    final uaCtrl = TextEditingController(text: existing?.userAgent ?? '');

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: VyseColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: VyseColors.stroke),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Padding(
            padding: const EdgeInsets.all(22),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Browser cookies · ${uri?.host ?? url}',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: VyseColors.text),
                ),
                const SizedBox(height: 6),
                Text(
                  'Open $url in your browser, pass the Cloudflare check, then paste the Cookie header (e.g. cf_clearance=...) and matching User-Agent below.',
                  style: TextStyle(fontSize: 13, color: VyseColors.textDim, height: 1.4),
                ),
                const SizedBox(height: 14),
                VyseSearchField(controller: cookieCtrl, hint: 'cf_clearance=...; ...'),
                const SizedBox(height: 10),
                VyseSearchField(controller: uaCtrl, hint: 'User-Agent (optional, must match browser)'),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (existing != null) ...[
                      PillButton(
                        label: 'Clear',
                        icon: Icons.delete_outline_rounded,
                        onTap: () async {
                          await AidokuCookies.clearForUrl(url);
                          if (ctx.mounted) Navigator.of(ctx).pop(true);
                        },
                      ),
                      const SizedBox(width: 8),
                    ],
                    PillButton(
                      label: 'Cancel',
                      icon: Icons.close_rounded,
                      onTap: () => Navigator.of(ctx).pop(false),
                    ),
                    const SizedBox(width: 8),
                    PillButton(
                      label: 'Save',
                      icon: Icons.check_rounded,
                      primary: true,
                      onTap: () async {
                        await AidokuCookies.saveForUrl(
                          url,
                          cookies: cookieCtrl.text,
                          userAgent: uaCtrl.text,
                        );
                        if (ctx.mounted) Navigator.of(ctx).pop(true);
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    cookieCtrl.dispose();
    uaCtrl.dispose();
    if (saved == true && mounted) _restart();
  }

  Widget _footer() {
    if (_error != null) {
      final err = _error;
      if (err is AidokuCloudflareError) {
        return EmptyState(
          icon: Icons.verified_user_outlined,
          title: 'Cloudflare check required',
          body: AidokuCookies.supportsNativeWebView
              ? 'Open the site in WebView, complete the verification check, and tap Done.'
              : 'This site requires a Cloudflare browser check. Paste your browser cookie (or verify on iPhone/Android).',
          action: (
            AidokuCookies.supportsNativeWebView ? 'Verify in WebView' : 'Set browser cookie',
            () => _openAidokuVerify(err.url),
          ),
        );
      }
      return EmptyState(
        icon: Icons.wifi_off_rounded,
        title: "Couldn't load manga",
        body: 'Check your connection and try again.',
        action: ('Retry', _loadMore),
      );
    }
    if (_done && _items.isEmpty) {
      return EmptyState(
        icon: Icons.search_off_rounded,
        title: _query.isEmpty ? 'Nothing here yet' : 'No results for "$_query"',
        body: 'Try a different title or tag.',
      );
    }
    if (_loading && _items.isNotEmpty) {
      return Padding(
        padding: EdgeInsets.all(28),
        child: Center(child: SizedBox.square(dimension: 22, child: CircularProgressIndicator(strokeWidth: 2, color: VyseColors.accent))),
      );
    }
    return const SizedBox(height: 12);
  }
}

class _ContinueShelf extends StatelessWidget {
  const _ContinueShelf({required this.coverW});
  final double coverW;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
        valueListenable: MangaHistory.revision,
        builder: (context, rev, _) => FutureBuilder<List<MangaProgress>>(
          key: ValueKey(rev),
          future: MangaHistory.load(),
          builder: (context, snap) {
            final rows = snap.data ?? const <MangaProgress>[];
            if (rows.isEmpty) return const SizedBox.shrink();
            return Shelf<MangaProgress>(
              key: ValueKey('continue/$rev'),
              title: 'Continue reading',
              load: () async => rows,
              itemWidth: coverW,
              itemHeight: coverW * 1.5 + 38,
              itemBuilder: (context, p, _) {
                final tag = 'manga/continue/${p.manga.id}';
                return MangaCard(
                  manga: p.manga,
                  heroTag: tag,
                  caption: p.chapterLabel ?? 'Chapter ${p.chapterIndex + 1}',
                  onTap: () => resumeReading(context, p),
                  onRemove: () => MangaHistory.remove(p.manga),
                );
              },
            );
          },
        ),
      );
}

class _FavoritesShelf extends StatelessWidget {
  const _FavoritesShelf({required this.coverW});
  final double coverW;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([MangaFavorites.items, MangaFavorites.revision]),
        builder: (context, _) {
          final favs = MangaFavorites.favorites;
          if (favs.isEmpty) return const SizedBox.shrink();
          return Shelf<Object>(
            key: ValueKey('favs/${favs.length}/${favs.first.id}'),
            title: 'Favorites',
            load: () async => favs.length > 19 ? <Object>[...favs.take(19), 'all'] : <Object>[...favs],
            itemWidth: coverW,
            itemHeight: coverW * 1.5 + 38,
            maxItems: 20,
            itemBuilder: (context, item, _) => switch (item) {
              final Manga m => MangaCard(
                manga: m,
                heroTag: 'manga/favs/${m.id}',
                onTap: () => openManga(context, m, heroTag: 'manga/favs/${m.id}'),
              ),
              _ => _SeeAll(open: () => const MangaLibraryPage(), width: coverW, height: coverW * 1.5),
            },
          );
        },
      );
}

/// Your comic plugins on the Manga page: a shelf of each one's first list, ending in a card that
/// opens all of its lists. A plugin that finds nothing, or fails, isn't shown. (A search asks
/// them with every other source.)
/// Installed Aidoku extensions' shelves on the Manga page.
class _AidokuShelves extends StatelessWidget {
  const _AidokuShelves({required this.coverW});
  final double coverW;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: MangaSites.adult,
        builder: (context, adult, _) => ValueListenableBuilder<List<AidokuSourceManifest>>(
          valueListenable: AidokuSources.installed,
          builder: (context, list, _) {
            final shown = [for (final a in list) if (adult || a.contentRating < 2) a];
            if (shown.isEmpty) return const SizedBox.shrink();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final a in shown)
                  Shelf<Object>(
                    key: ValueKey('aidoku/${a.id}/v${a.version}'),
                    title: '${a.name} · ${a.listings.isEmpty ? 'Browse' : a.listings.first.name}',
                    hideOnError: true,
                    load: () async {
                      final l = await AidokuSources.browse(a);
                      return l.isEmpty ? const <Object>[] : <Object>[...l.take(19), a];
                    },
                    itemWidth: coverW,
                    itemHeight: coverW * 1.5 + 38,
                    itemBuilder: (context, item, _) => switch (item) {
                      final Manga m => MangaCard(
                          manga: m,
                          heroTag: 'manga/aidoku/${a.id}/${m.id}',
                          onTap: () => openManga(context, m, heroTag: 'manga/aidoku/${a.id}/${m.id}'),
                        ),
                      _ => _SeeAll(open: () => MangaPage(aidoku: a), width: coverW, height: coverW * 1.5),
                    },
                  ),
              ],
            );
          },
        ),
      );
}

class _PluginShelves extends StatelessWidget {
  const _PluginShelves({required this.coverW});
  final double coverW;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<List<Addon>>(
    valueListenable: Addons.list,
    builder: (context, addons, _) => FutureBuilder<List<ComicSource>>(
      // (asked again when your addons change: a repository added, a plugin turned off)
      key: ValueKey(Object.hashAll([for (final a in addons) if (a.plugins) '${a.manifestUrl}${a.enabled}${a.comicsOff.join(',')}'])),
      future: PluginComics.sources(),
      builder: (context, snap) {
        final sources = [for (final s in snap.data ?? const <ComicSource>[]) if (s.shelves.isNotEmpty) s];
        if (sources.isEmpty) return const SizedBox.shrink();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final s in sources)
              Shelf<Object>(
                key: ValueKey('comics/${s.key}'),
                title: '${s.name} · ${s.shelves.first.name}',
                hideOnError: true,
                load: () async {
                  final l = await PluginComics.page(s, s.shelves.first);
                  return l.isEmpty ? const <Object>[] : <Object>[...l.take(19), s];
                },
                itemWidth: coverW,
                itemHeight: coverW * 1.5 + 38,
                itemBuilder: (context, item, _) => switch (item) {
                  final Manga m => MangaCard(
                    manga: m,
                    heroTag: 'manga/plugin/${s.key}/${m.id}',
                    onTap: () => openManga(context, m, heroTag: 'manga/plugin/${s.key}/${m.id}'),
                  ),
                  _ => _SeeAll(open: () => MangaPage(source: s), width: coverW, height: coverW * 1.5),
                },
              ),
          ],
        );
      },
    ),
  );
}

/// The end of a site's or comic plugin's shelf: all of its lists, on a page of its own.
class _SeeAll extends StatelessWidget {
  const _SeeAll({required this.open, required this.width, required this.height});
  final Widget Function() open;
  final double width, height;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      SizedBox(
        width: width,
        height: height,
        child: OutlineCard(
          label: 'See all',
          onTap: () => Navigator.of(context).push(ShellRoute(child: open())),
          builder: (hovered) => ColoredBox(
            color: hovered ? VyseColors.surfaceHi : const Color(0xFF0D0F18),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.arrow_forward_rounded, size: 26, color: hovered ? VyseColors.text : VyseColors.textDim),
                const SizedBox(height: 8),
                Text('See all', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: hovered ? VyseColors.text : VyseColors.textDim)),
              ],
            ),
          ),
        ),
      ),
    ],
  );
}

/// A source with a slider on the Manga page: the built-in one, a comic plugin, a site.
class _Provider {
  const _Provider({required this.key, required this.name, required this.list, required this.latest, this.search, required this.open});

  factory _Provider.site(MangaSite s) => _Provider(
        key: 'site/${s.id}',
        name: s.name,
        list: s.lists.first,
        latest: () => SiteComics.page(s, s.lists.first),
        search: s.searchable ? (q) => SiteComics.search(s, q) : null,
        open: (q) => MangaPage(site: s, initialQuery: q),
      );

  factory _Provider.aidoku(AidokuSourceManifest a) => _Provider(
        key: 'aidoku/${a.id}',
        name: a.name,
        list: a.listings.isEmpty ? 'Browse' : a.listings.first.name,
        latest: () => AidokuSources.browse(a),
        search: (q) => AidokuSources.search(a, q),
        open: (q) => MangaPage(aidoku: a, initialQuery: q),
      );

  factory _Provider.plugin(ComicSource c) => _Provider(
        key: 'plugin/${c.key}',
        name: c.name,
        list: c.shelves.isEmpty ? 'Latest' : c.shelves.first.name,
        latest: () => c.shelves.isEmpty ? Future.value(const <Manga>[]) : PluginComics.page(c, c.shelves.first),
        search: c.search == null ? null : (q) => PluginComics.page(c, c.search!, search: q),
        open: (q) => MangaPage(source: c, initialQuery: q),
      );

  final String key, name;

  /// The list its slider shows.
  final String list;
  final Future<List<Manga>> Function() latest;
  final Future<List<Manga>> Function(String query)? search;

  /// Its own page (searching for a query, from a search's slider).
  final Widget Function(String? query) open;
}

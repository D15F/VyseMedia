import 'dart:ui';

import 'package:flutter/gestures.dart' show kBackMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/layout.dart';
import '../../core/nav.dart';
import '../../core/theme.dart';
import '../../core/lean.dart';
import '../../data/manga/aidoku/aidoku_sources.dart';
import '../../data/manga/manga_folders.dart';
import '../../data/manga/manga_library.dart';
import '../../data/manga/manga_source_match.dart';
import '../../core/nav_sections.dart' show NavLayout;
import '../../data/downloads/downloads.dart' show DownloadKind, DownloadState, Downloads;
import '../../data/manga/plugin_comics.dart';
import '../../data/manga/sites/site_comics.dart';
import '../../data/manga/sites/site_list.dart' show MangaSites;
import '../../models/manga/manga.dart';
import '../../models/manga/manga_chapter.dart';
import '../../widgets/common.dart';
import 'manga_widgets.dart';
import '../../widgets/media_rows.dart';
import '../../widgets/page_scrollbar.dart';
import '../../widgets/section_chrome.dart';
import 'manga_page.dart';
import 'manga_download_page.dart';
import 'manga_reader_page.dart';
import 'manga_source_picker.dart';

/// A series, built like the movie Details page: the cover blown up and blurred as a full-screen
/// backdrop, cover + facts + actions over it, then every chapter as a grid of flat tiles.
class MangaDetailsPage extends StatefulWidget {
  const MangaDetailsPage({super.key, required this.manga, this.heroTag});
  final Manga manga;
  final String? heroTag;

  @override
  State<MangaDetailsPage> createState() => _MangaDetailsPageState();
}

class _MangaDetailsPageState extends State<MangaDetailsPage> {
  final _scroll = ScrollController();
  late Future<List<MangaChapter>> _chapters = chaptersOf(widget.manga);
  late Future<MangaProgress?> _progress = MangaHistory.forManga(widget.manga);
  bool _newestFirst = true;
  bool _synopsisOpen = false;

  /// The series: as it was opened, then (a plugin's, a site's) with its details once they come.
  late Manga _m = widget.manga;
  Manga get m => _m;

  @override
  void initState() {
    super.initState();
    MangaFavorites.load();
    MangaFolders.load();
    MangaHistory.revision.addListener(_refreshProgress);
    MangaFavorites.revision.addListener(_onLibraryChanged);
    Downloads.instance.addListener(_onDownloads);
    Downloads.instance.initialize().then((_) => _onDownloads());
    _refreshSourceDetails();
  }

  String? _lastFetchedTargetId;

  void _refreshSourceDetails() {
    final target = MangaFavorites.linkedOf(widget.manga.id) ?? widget.manga;
    if (MangaSourceMatch.isImported(target.id) || _lastFetchedTargetId == target.id) return;
    _lastFetchedTargetId = target.id;
    if (AidokuSources.isAidoku(target.id)) {
      AidokuSources.series(target).then((x) {
        if (mounted) setState(() => _m = _enrich(_m, x.manga));
      }, onError: (Object _) {});
    } else if (PluginComics.isPlugin(target.id)) {
      PluginComics.series(target).then((x) {
        if (mounted) setState(() => _m = _enrich(_m, x.manga));
      }, onError: (Object _) {});
    } else if (MangaSites.isSite(target.id)) {
      SiteComics.series(target).then((x) {
        if (mounted) setState(() => _m = _enrich(_m, x.manga));
      }, onError: (Object _) {});
    } else if (_m.cover == null || (_m.synopsis?.isEmpty ?? true)) {
      mangaService.getSeriesDetail(target.id).then((detail) {
        if (mounted) setState(() => _m = _enrich(_m, detail));
      }, onError: (Object _) {});
    }
  }

  Manga _enrich(Manga base, Manga detail) => Manga(
        id: base.id,
        title: base.title.isNotEmpty ? base.title : detail.title,
        coverSmall: base.coverSmall ?? detail.coverSmall ?? detail.coverNormal,
        coverNormal: base.coverNormal ?? detail.coverNormal ?? detail.coverSmall,
        type: (base.type?.isNotEmpty ?? false) ? base.type : detail.type,
        status: (base.status?.isNotEmpty ?? false) ? base.status : detail.status,
        year: (base.year?.isNotEmpty ?? false) ? base.year : detail.year,
        author: (base.author?.isNotEmpty ?? false) ? base.author : detail.author,
        tags: base.tags.isNotEmpty ? base.tags : detail.tags,
        synopsis: (base.synopsis?.isNotEmpty ?? false) ? base.synopsis : detail.synopsis,
        url: base.url,
      );

  void _onLibraryChanged() {
    if (!mounted) return;
    final updated = MangaFavorites.items.value.where((x) => x.id == m.id).firstOrNull;
    setState(() {
      if (updated != null) _m = _enrich(_m, updated);
    });
    _refreshSourceDetails();
  }

  Future<void> _switchSource() async {
    final changed = await openMangaSourcePicker(context, m);
    if (!changed || !mounted) return;
    setState(() {
      _chapters = chaptersOf(m);
    });
    _refreshSourceDetails();
  }

  @override
  void dispose() {
    MangaHistory.revision.removeListener(_refreshProgress);
    MangaFavorites.revision.removeListener(_onLibraryChanged);
    Downloads.instance.removeListener(_onDownloads);
    _scroll.dispose();
    super.dispose();
  }

  void _refreshProgress() => setState(() {
        _progress = MangaHistory.forManga(m);
      });

  // (the chapters' Downloaded marks: drawn again when a chapter finishes, not at each tick)
  int _saved = -1;
  void _onDownloads() {
    final n = Downloads.instance.items.where((d) => d.kind == DownloadKind.manga && d.state == DownloadState.done).length;
    if (n == _saved || !mounted) return;
    _saved = n;
    setState(() {});
  }

  void _back() => Navigator.of(context).maybePop();

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    if (e.logicalKey == LogicalKeyboardKey.escape || e.logicalKey == LogicalKeyboardKey.backspace) {
      _back();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _read(List<MangaChapter> chapters, int index, {int page = 0}) =>
      openReader(context, manga: m, chapters: chapters, index: index, startPage: page);

  @override
  Widget build(BuildContext context) {
    final phone = Layout.isPhone(context);
    final inset = Layout.inset(context);
    final right = pageRight(context);

    return Focus(
      autofocus: true,
      onKeyEvent: _onKey,
      child: Listener(
        onPointerDown: (e) {
          if (e.buttons & kBackMouseButton != 0) _back();
        },
        child: ColoredBox(
          color: VyseColors.bg,
          child: Stack(children: [
            Positioned.fill(child: _Backdrop(url: m.cover, scroll: _scroll)),
            PageScrollbar(
              controller: _scroll,
              child: CustomScrollView(controller: _scroll, slivers: [
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(inset - 8, Layout.topChrome(context) + (phone ? 10 : 22), right, phone ? 8 : 14),
                  sliver: SliverToBoxAdapter(child: Align(alignment: Alignment.centerLeft, child: BackLink(onTap: _back))),
                ),
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(inset, 0, right, phone ? 28 : 44),
                  sliver: SliverToBoxAdapter(child: phone ? _phoneHero() : _wideHero()),
                ),
                _chapterSlivers(inset, right),
                SliverToBoxAdapter(child: SizedBox(height: pageBottom(context))),
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _cover(double w) => Container(
        width: w,
        height: w * 1.5,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: .55), blurRadius: 30, offset: const Offset(0, 14))],
        ),
        clipBehavior: Clip.antiAlias,
        child: Hero(
          tag: widget.heroTag ?? 'manga/details/${m.id}',
          child: NetImage(url: m.cover, fallback: Icons.menu_book_rounded),
        ),
      );

  Widget _wideHero() => Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        _cover((MediaQuery.sizeOf(context).width * .14).clamp(200.0, 280.0)),
        const SizedBox(width: 36),
        Expanded(child: _info()),
      ]);

  Widget _phoneHero() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Center(child: _cover(180)),
        const SizedBox(height: 22),
        _info(),
      ]);

  Widget _info() {
    final phone = Layout.isPhone(context);
    final srcLabel = MangaSourceMatch.sourceLabelOf(m);
    final meta = [
      m.type,
      m.year,
      m.status,
      if (srcLabel != 'Unmatched') srcLabel,
    ].nonNulls.where((s) => s.isNotEmpty).toList();
    final synopsis = m.synopsis?.trim() ?? '';
    return FadeSlideIn(
      offset: 14,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(m.title, style: TextStyle(fontSize: phone ? 28 : 44, fontWeight: FontWeight.w800, letterSpacing: -1.3, height: 1.04)),
        const SizedBox(height: 10),
        Text.rich(
          TextSpan(children: [
            if (m.author != null && m.author!.isNotEmpty)
              TextSpan(text: m.author, style: TextStyle(color: VyseColors.text, fontWeight: FontWeight.w600)),
            for (final (i, x) in meta.indexed) TextSpan(text: i == 0 && (m.author ?? '').isEmpty ? x : '  ·  $x'),
          ]),
          style: TextStyle(color: VyseColors.textSoft, fontSize: 14),
        ),
        if (synopsis.isNotEmpty) ...[
          const SizedBox(height: 16),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: Pressable(
              onTap: () => setState(() => _synopsisOpen = !_synopsisOpen),
              builder: (context, _, _) => AnimatedSize(
                duration: const Duration(milliseconds: 260),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topLeft,
                child: Text(synopsis,
                    maxLines: _synopsisOpen ? null : 4,
                    overflow: _synopsisOpen ? null : TextOverflow.ellipsis,
                    style: TextStyle(color: VyseColors.textSoft, fontSize: 14, height: 1.6)),
              ),
            ),
          ),
        ],
        if (m.tags.isNotEmpty) ...[
          const SizedBox(height: 16),
          Wrap(spacing: 6, runSpacing: 6, children: [
            for (final t in m.tags.take(12))
              TagPill(t, onTap: () => Navigator.of(context).push(ShellRoute(child: MangaPage(initialTag: t)))),
          ]),
        ],
        const SizedBox(height: 24),
        _actions(),
      ]),
    );
  }

  Widget _actions() => FutureBuilder<List<MangaChapter>>(
        future: _chapters,
        builder: (context, chaps) => FutureBuilder<MangaProgress?>(
          future: _progress,
          builder: (context, prog) {
            final order = readingOrder(chaps.data ?? const []);
            final p = prog.data;
            final at = p?.indexIn(order) ?? 0;
            final startPage = p?.pageIn(order) ?? 0;
            final caughtUp = p?.isCaughtUpIn(order) ?? false;
            final resume = p != null && at >= 0 && at < order.length;
            final srcLabel = MangaSourceMatch.sourceLabelOf(m);
            return Wrap(spacing: 10, runSpacing: 10, children: [
              PillButton(
                primary: true,
                icon: Icons.auto_stories_rounded,
                label: order.isEmpty
                    ? (chaps.connectionState == ConnectionState.waiting ? 'Loading…' : 'No chapters')
                    : caughtUp
                        ? 'Caught up · ${order[at].label}'
                        : resume
                            ? 'Continue ${order[at].label}${startPage > 0 ? ' · p. ${startPage + 1}' : ''}'
                            : 'Start reading',
                onTap: order.isEmpty ? () {} : () => resume ? _read(order, at, page: startPage) : _read(order, 0),
              ),
              ListenableBuilder(
                listenable: Listenable.merge([MangaFavorites.items, MangaFavorites.revision]),
                builder: (context, _) {
                  final on = MangaFavorites.isFavorite(m);
                  return PillButton(
                    icon: on ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                    label: on ? 'Favorited' : 'Favorite',
                    onTap: () => MangaFavorites.toggle(m),
                  );
                },
              ),
              ListenableBuilder(
                listenable: Listenable.merge([MangaFavorites.revision, MangaFolders.items]),
                builder: (context, _) {
                  final fids = MangaFavorites.foldersOf(m.id);
                  final valid = [
                    for (final id in fids)
                      if (MangaFolders.byId(id) case final f?) f.name,
                  ];
                  final label = valid.isEmpty
                      ? 'Folders'
                      : (valid.length == 1 ? valid.single : '${valid.length} folders');
                  return PillButton(
                    icon: valid.isEmpty ? Icons.folder_outlined : Icons.folder_rounded,
                    label: label,
                    onTap: () => openMangaFoldersSheet(context, m),
                  );
                },
              ),
              PillButton(
                icon: Icons.swap_horiz_rounded,
                label: srcLabel == 'Unmatched' ? 'Pick source' : 'Source: $srcLabel',
                onTap: _switchSource,
              ),
              // (all of it or the chapters you pick, into Downloads; not on a TV, which has none)
              if (NavLayout.downloadsHere && order.isNotEmpty)
                PillButton(
                  icon: Icons.download_rounded,
                  label: 'Download',
                  onTap: () => Navigator.of(context).push(ShellRoute(child: MangaDownloadPage(manga: m, chapters: order))),
                ),
            ]);
          },
        ),
      );

  Widget _chapterSlivers(double inset, double right) => FutureBuilder<List<MangaChapter>>(
        future: _chapters,
        builder: (context, snap) {
          if (snap.hasError) {
            return SliverToBoxAdapter(
              child: EmptyState(
                icon: Icons.wifi_off_rounded,
                title: "Couldn't load chapters",
                body: 'Check your connection and try again.',
                action: ('Retry', () => setState(() {
                      _chapters = chaptersOf(widget.manga);
                    })),
              ),
            );
          }
          if (!snap.hasData) {
            return SliverPadding(
              padding: EdgeInsets.fromLTRB(inset, 0, right, 0),
              sliver: SliverGrid.builder(
                gridDelegate: _grid,
                itemCount: 24,
                itemBuilder: (_, _) => const Shimmer(child: SkeletonBox(width: double.infinity, height: 60, radius: 10)),
              ),
            );
          }
          final order = readingOrder(snap.data!);
          if (order.isEmpty) {
            final unmatched = MangaSourceMatch.isImported(m.id) && MangaFavorites.linkedOf(m.id) == null;
            return SliverToBoxAdapter(
              child: EmptyState(
                icon: unmatched ? Icons.travel_explore_rounded : Icons.menu_book_outlined,
                title: unmatched ? 'Pick a source for this series' : 'No chapters yet',
                body: unmatched
                    ? 'No automatic title match was found. Choose which VyseTV source to read "${m.title}" from.'
                    : 'Check back later or try switching sources.',
                action: ('Switch source', _switchSource),
              ),
            );
          }
          return FutureBuilder<MangaProgress?>(
            future: _progress,
            builder: (context, prog) {
              final p = prog.data;
              final current = p?.indexIn(order);
              final caughtUp = p?.isCaughtUpIn(order) ?? false;
              int indexAt(int i) => _newestFirst ? order.length - 1 - i : i;
              return SliverMainAxisGroup(slivers: [
                SliverToBoxAdapter(child: ShelfHeader(title: '${order.length} chapters')),
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(inset, 0, right, 14),
                  sliver: SliverToBoxAdapter(
                    child: Wrap(spacing: 4, children: [
                      FilterChipPill(label: 'Newest first', selected: _newestFirst, onTap: () => setState(() => _newestFirst = true)),
                      FilterChipPill(label: 'Oldest first', selected: !_newestFirst, onTap: () => setState(() => _newestFirst = false)),
                    ]),
                  ),
                ),
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(inset, 0, right, 0),
                  sliver: SliverGrid.builder(
                    gridDelegate: _grid,
                    itemCount: order.length,
                    itemBuilder: (context, i) {
                      final index = indexAt(i);
                      final isCurrent = !caughtUp && index == current;
                      final isRead = p?.isChapterRead(order, index) ?? false;
                      return _ChapterTile(
                        chapter: order[index],
                        current: isCurrent,
                        read: isRead,
                        saved: Downloads.instance.savedChapter(order[index].id) != null,
                        onTap: () => isCurrent ? _read(order, index, page: p!.pageIn(order)) : _read(order, index),
                      );
                    },
                  ),
                ),
              ]);
            },
          );
        },
      );

  static const _grid = SliverGridDelegateWithMaxCrossAxisExtent(
    maxCrossAxisExtent: 240,
    mainAxisExtent: 60,
    mainAxisSpacing: 10,
    crossAxisSpacing: 10,
  );
}

/// Full-screen backdrop, same recipe as the movie Details page: even dim, a heavier left side
/// behind the text, a melt into the page at the bottom, and more dark as you scroll.
class _Backdrop extends StatelessWidget {
  const _Backdrop({required this.url, required this.scroll});
  final String? url;
  final ScrollController scroll;

  @override
  Widget build(BuildContext context) {
    final bg = VyseColors.bg;
    return Stack(fit: StackFit.expand, children: [
      // Lean (a TV): the cover as a wash of its colours, dim and all, in one draw. A live blur
      // is an off-screen copy of the screen blurred again for every frame (ArtWash).
      if (Lean.on)
        ScrollVeil(scroll: scroll, base: .58, builder: (context, dim) => ArtWash(url: url, sigma: 36, filter: ArtWash.veil(dim)))
      else ...[
        if (url != null)
          ClipRect(
            child: ImageFiltered(
              imageFilter: ImageFilter.blur(sigmaX: 36, sigmaY: 36, tileMode: TileMode.clamp),
              child: Transform.scale(scale: 1.15, child: NetImage(url: url)),
            ),
          ),
        ColoredBox(color: bg.withValues(alpha: .58)),
      ],
      // (each laid only as far as it reaches: Scrim)
      Scrim.left(alphas: [.75, .2, 0], stops: [0, .45, .8]),
      Scrim.bottom(alphas: [1, .6, 0], stops: [0, .3, .65]),
      // (lean: the wash's own veil deepens with the scroll instead, ScrollVeil)
      if (!Lean.on)
        IgnorePointer(
        child: ListenableBuilder(
          listenable: scroll,
          builder: (context, _) {
            final t = scroll.hasClients ? (scroll.offset / 500).clamp(0.0, 1.0) : 0.0;
            return ColoredBox(color: bg.withValues(alpha: .55 * t));
          },
        ),
      ),
    ]);
  }
}

/// One chapter: a flat tile with the white hover outline. Read chapters dim; the one you're on
/// carries an amber edge.
class _ChapterTile extends StatelessWidget {
  const _ChapterTile({required this.chapter, required this.current, required this.read, required this.onTap, this.saved = false});
  final MangaChapter chapter;
  final bool current;
  final bool read;

  /// It is in Downloads: it reads from this device.
  final bool saved;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => OutlineCard(
        label: chapter.label,
        radius: 10,
        onTap: onTap,
        builder: (hovered) => AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          color: hovered || current ? VyseColors.surfaceHi : VyseColors.bg,
          child: Row(children: [
            AnimatedContainer(duration: const Duration(milliseconds: 200), width: 3, color: current ? VyseColors.accent : Colors.transparent),
            const SizedBox(width: 13),
            Expanded(
              child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(chapter.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: read && !hovered ? VyseColors.textFaint : VyseColors.text,
                    )),
                if (chapter.subtitle != null || current) ...[
                  const SizedBox(height: 2),
                  Text(current ? 'Reading' : chapter.subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: current ? VyseColors.accent : VyseColors.textFaint)),
                ],
              ]),
            ),
            if (saved)
              Padding(padding: EdgeInsets.only(right: read ? 4 : 12), child: Icon(Icons.download_done_rounded, size: 16, color: VyseColors.accent)),
            if (read)
              Padding(padding: EdgeInsets.only(right: 12), child: Icon(Icons.check_rounded, size: 16, color: VyseColors.textFaint)),
          ]),
        ),
      );
}

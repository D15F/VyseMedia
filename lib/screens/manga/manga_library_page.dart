import 'package:flutter/material.dart';

import '../../core/layout.dart';
import '../../core/nav.dart';
import '../../core/theme.dart';
import '../../data/manga/manga_folders.dart';
import '../../data/manga/manga_library.dart';
import '../../dpad/dpad_traversal.dart';
import '../../models/manga/manga.dart';
import '../../widgets/common.dart';
import '../../widgets/page_scrollbar.dart';
import '../../widgets/section_chrome.dart';
import 'manga_backup_dialog.dart';
import 'manga_page.dart' show openManga;
import 'manga_source_picker.dart';
import 'manga_widgets.dart';

Future<void> openMangaLibrary(BuildContext context, {String? initialFolderId}) =>
    Navigator.of(context).push(ShellRoute(child: MangaLibraryPage(initialFolderId: initialFolderId)));

enum _LibrarySort {
  recent('Recently added'),
  lastRead('Last read'),
  alphabetical('A–Z');

  const _LibrarySort(this.label);
  final String label;
}

/// Dedicated Manga Library page: Mihon-style folder tabs (`All`, each custom folder, and
/// `Uncategorized`), search & sort controls, folder management, and `.tachibk` backup import/export.
class MangaLibraryPage extends StatefulWidget {
  const MangaLibraryPage({super.key, this.initialFolderId});

  /// Optional folder id to open on (`null` = All, `''` = Uncategorized).
  final String? initialFolderId;

  @override
  State<MangaLibraryPage> createState() => _MangaLibraryPageState();
}

class _MangaLibraryPageState extends State<MangaLibraryPage> {
  final _scroll = ScrollController();
  final _searchCtrl = TextEditingController();

  static const _favoritesTabId = '__favorites__';

  late String? _activeFolder = widget.initialFolderId;
  String _query = '';
  _LibrarySort _sort = _LibrarySort.recent;

  @override
  void initState() {
    super.initState();
    MangaFavorites.load();
    MangaFolders.load();
    _searchCtrl.addListener(() {
      final next = _searchCtrl.text.trim();
      if (next != _query) setState(() => _query = next);
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _pickFolder(String? folderId) {
    if (_activeFolder == folderId) return;
    setState(() => _activeFolder = folderId);
    if (_scroll.hasClients && _scroll.offset > 0) _scroll.jumpTo(0);
  }

  void _cycleSort() {
    const all = _LibrarySort.values;
    setState(() => _sort = all[(all.indexOf(_sort) + 1) % all.length]);
  }

  List<Manga> _filteredSeries({
    required List<Manga> base,
    required Map<String, MangaProgress> progressById,
  }) {
    final q = _query.toLowerCase();
    final filtered = q.isEmpty
        ? [...base]
        : [
            for (final m in base)
              if (m.title.toLowerCase().contains(q) ||
                  (m.author?.toLowerCase().contains(q) ?? false) ||
                  m.tags.any((t) => t.toLowerCase().contains(q)))
                m,
          ];

    switch (_sort) {
      case _LibrarySort.recent:
        // Preserve library order, preferring newer addedAt when available
        final pos = {for (final (i, m) in filtered.indexed) m.id: i};
        filtered.sort((a, b) {
          final aa = MangaFavorites.metaOf(a.id).addedAt;
          final ab = MangaFavorites.metaOf(b.id).addedAt;
          if (aa != ab && (aa > 0 || ab > 0)) return ab.compareTo(aa);
          return pos[a.id]!.compareTo(pos[b.id]!);
        });
      case _LibrarySort.lastRead:
        final pos = {for (final (i, m) in filtered.indexed) m.id: i};
        filtered.sort((a, b) {
          final ta = progressById[a.id]?.lastReadMs ?? 0;
          final tb = progressById[b.id]?.lastReadMs ?? 0;
          if (ta != tb) return tb.compareTo(ta);
          return pos[a.id]!.compareTo(pos[b.id]!);
        });
      case _LibrarySort.alphabetical:
        filtered.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    }
    return filtered;
  }

  @override
  Widget build(BuildContext context) {
    final ff = Layout.of(context);
    final phone = ff == FormFactor.phone;
    final inset = Layout.inset(context);
    final right = pageRight(context);
    final top = Layout.topChrome(context) + (phone ? 12 : 34);
    final width = MediaQuery.sizeOf(context).width;
    final coverW = switch (ff) {
      FormFactor.phone => width < 380 ? 102.0 : 112.0,
      FormFactor.tablet => 140.0,
      FormFactor.desktop => (width * .1).clamp(150.0, 190.0),
    };

    return ColoredBox(
      color: VyseColors.bg,
      child: Stack(
        children: [
          const Positioned(top: -220, right: -160, child: PageGlow()),
          ListenableBuilder(
            listenable: Listenable.merge([
              MangaFavorites.items,
              MangaFavorites.revision,
              MangaFolders.items,
              MangaHistory.revision,
            ]),
            builder: (context, _) {
              final allFavs = MangaFavorites.items.value;
              final likedFavs = MangaFavorites.favorites;
              final folders = MangaFolders.items.value;

              // Ensure _activeFolder falls back to All if the selected folder was deleted
              final selectedFolder = _activeFolder == null || _activeFolder!.isEmpty
                  ? _activeFolder
                  : _activeFolder == _favoritesTabId
                      ? (likedFavs.isNotEmpty ? _favoritesTabId : null)
                      : (folders.any((f) => f.id == _activeFolder) ? _activeFolder : null);

              final uncategorized = MangaFolders.seriesIn('');
              final showUncategorizedTab = folders.isNotEmpty && uncategorized.isNotEmpty;
              final effectiveFolder = selectedFolder == '' && !showUncategorizedTab ? null : selectedFolder;
              final inTab = effectiveFolder == _favoritesTabId
                  ? likedFavs
                  : MangaFolders.seriesIn(effectiveFolder);

              final subtitle = allFavs.isEmpty && folders.isEmpty
                  ? 'Save series or import a Mihon / Tachiyomi backup'
                  : [
                      '${allFavs.length} ${allFavs.length == 1 ? 'series' : 'series'}',
                      if (folders.isNotEmpty) '${folders.length} ${folders.length == 1 ? 'folder' : 'folders'}',
                      'Synced with your Vyse account',
                    ].join(' · ');

              return FutureBuilder<List<MangaProgress>>(
                key: ValueKey(MangaHistory.revision.value),
                future: MangaHistory.load(),
                builder: (context, progSnap) {
                  final progressById = {
                    for (final p in progSnap.data ?? const <MangaProgress>[]) p.manga.id: p,
                  };
                  final visible = _filteredSeries(base: inTab, progressById: progressById);

                  final tabs = <({String? id, String label, IconData? icon})>[
                    (id: null, label: 'All · ${allFavs.length}', icon: null),
                    if (likedFavs.isNotEmpty)
                      (id: _favoritesTabId, label: 'Favorites · ${likedFavs.length}', icon: Icons.favorite_rounded),
                    for (final f in folders)
                      (
                        id: f.id,
                        label: '${f.name} · ${MangaFolders.seriesIn(f.id).length}',
                        icon: Icons.folder_outlined,
                      ),
                    if (showUncategorizedTab)
                      (id: '', label: 'Default · ${uncategorized.length}', icon: null),
                  ];

                  return PageScrollbar(
                    controller: _scroll,
                    child: CustomScrollView(
                      controller: _scroll,
                      slivers: [
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(inset, top, right, phone ? 12 : 18),
                          sliver: SliverToBoxAdapter(
                            child: SectionHeader(
                              title: 'Library',
                              subtitle: subtitle,
                              trailing: phone
                                  ? null
                                  : Wrap(
                                      spacing: 8,
                                      runSpacing: 8,
                                      children: [
                                        PillButton(
                                          label: 'Folders',
                                          icon: Icons.create_new_folder_outlined,
                                          onTap: () => openManageFoldersDialog(context),
                                        ),
                                        PillButton(
                                          primary: allFavs.isEmpty,
                                          label: 'Backup',
                                          icon: Icons.inventory_2_outlined,
                                          onTap: () => openMangaBackupDialog(context),
                                        ),
                                      ],
                                    ),
                            ),
                          ),
                        ),
                        if (phone)
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(inset, 0, right, 12),
                            sliver: SliverToBoxAdapter(
                              child: Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  PillButton(
                                    primary: allFavs.isEmpty,
                                    label: 'Backup',
                                    icon: Icons.inventory_2_outlined,
                                    onTap: () => openMangaBackupDialog(context),
                                  ),
                                  PillButton(
                                    label: 'Folders',
                                    icon: Icons.create_new_folder_outlined,
                                    onTap: () => openManageFoldersDialog(context),
                                  ),
                                  if (allFavs.isNotEmpty)
                                    PillButton(
                                      icon: Icons.sort_rounded,
                                      label: _sort.label,
                                      onTap: _cycleSort,
                                    ),
                                ],
                              ),
                            ),
                          ),
                        if (allFavs.isNotEmpty || folders.isNotEmpty) ...[
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(inset, 0, right, 14),
                            sliver: SliverToBoxAdapter(
                              child: phone
                                  ? VyseSearchField(
                                      controller: _searchCtrl,
                                      hint: 'Filter library',
                                    )
                                  : Wrap(
                                      spacing: 12,
                                      runSpacing: 10,
                                      crossAxisAlignment: WrapCrossAlignment.center,
                                      children: [
                                        ConstrainedBox(
                                          constraints: const BoxConstraints(maxWidth: 480),
                                          child: VyseSearchField(
                                            controller: _searchCtrl,
                                            hint: 'Filter library by title, author, or tag',
                                          ),
                                        ),
                                        PillButton(
                                          icon: Icons.sort_rounded,
                                          label: _sort.label,
                                          onTap: _cycleSort,
                                        ),
                                      ],
                                    ),
                            ),
                          ),
                          if (tabs.length > 1)
                            SliverToBoxAdapter(
                              child: DpadRail(
                                child: SizedBox(
                                  height: 36,
                                  child: ListView.separated(
                                    scrollDirection: Axis.horizontal,
                                    padding: EdgeInsets.only(left: inset, right: right),
                                    itemCount: tabs.length,
                                    separatorBuilder: (_, _) => const SizedBox(width: 8),
                                    itemBuilder: (_, i) {
                                      final t = tabs[i];
                                      return FilterChipPill(
                                        label: t.label,
                                        icon: t.icon,
                                        selected: effectiveFolder == t.id,
                                        tab: true,
                                        onTap: () => _pickFolder(t.id),
                                      );
                                    },
                                  ),
                                ),
                              ),
                            ),
                          const SliverToBoxAdapter(child: SizedBox(height: 22)),
                        ],
                        if (allFavs.isEmpty)
                          SliverToBoxAdapter(
                            child: EmptyState(
                              icon: Icons.collections_bookmark_outlined,
                              title: 'Your manga library is empty',
                              body:
                                  'Favorite any series to keep it here, or import a Mihon / Tachiyomi backup (.tachibk, .proto.gz, or .json) with all your folders and reading progress.',
                              action: ('Import backup', () => openMangaBackupDialog(context)),
                            ),
                          )
                        else if (visible.isEmpty)
                          SliverToBoxAdapter(
                            child: EmptyState(
                              icon: _query.isNotEmpty ? Icons.search_off_rounded : Icons.folder_open_rounded,
                              title: _query.isNotEmpty ? 'No matches for "$_query"' : 'This folder is empty',
                              body: _query.isNotEmpty
                                  ? 'Try another title, author, or folder tab.'
                                  : 'Open any manga series and press Folders (or hold OK on a card) to add it here.',
                            ),
                          )
                        else
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(inset, 4, right, 0),
                            sliver: captionedGrid(
                              maxWidth: coverW,
                              aspect: 1.5,
                              caption: 40,
                              itemCount: visible.length,
                              itemBuilder: (context, i) {
                                final m = visible[i];
                                final prog = progressById[m.id];
                                final caption = prog == null
                                    ? null
                                    : (prog.chapterLabel ?? 'Chapter ${prog.chapterIndex + 1}');
                                final tag = 'manga/lib/${effectiveFolder ?? 'all'}/${m.id}';
                                return FadeSlideIn(
                                  key: ValueKey('${effectiveFolder ?? 'all'}/${m.id}'),
                                  delay: Duration(milliseconds: 20 * (i % 12)),
                                  offset: 8,
                                  child: MangaCard(
                                    manga: m,
                                    heroTag: tag,
                                    caption: caption,
                                    onTap: () => openManga(context, m, heroTag: tag),
                                    onLongPressAction: () => openMangaFoldersSheet(context, m),
                                  ),
                                );
                              },
                            ),
                          ),
                        SliverToBoxAdapter(child: SizedBox(height: pageBottom(context))),
                      ],
                    ),
                  );
                },
              );
            },
          ),
        ],
      ),
    );
  }
}

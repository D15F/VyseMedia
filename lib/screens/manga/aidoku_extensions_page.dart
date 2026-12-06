import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../../core/layout.dart';
import '../../core/nav.dart';
import '../../core/theme.dart';
import '../../data/manga/aidoku/aidoku_models.dart';
import '../../data/manga/aidoku/aidoku_sources.dart';
import '../../data/manga/sites/site_list.dart';
import '../../widgets/common.dart';
import '../../widgets/page_scrollbar.dart';
import '../../widgets/section_chrome.dart';
import 'manga_page.dart';
import 'manga_sources_page.dart' show languageName;

Future<void> openAidokuExtensions(BuildContext context) =>
    Navigator.of(context).push(ShellRoute(child: const AidokuExtensionsPage()));

/// Manage Aidoku repositories and install/update/uninstall native `.aix` extensions.
class AidokuExtensionsPage extends StatefulWidget {
  const AidokuExtensionsPage({super.key});

  @override
  State<AidokuExtensionsPage> createState() => _AidokuExtensionsPageState();
}

class _AidokuExtensionsPageState extends State<AidokuExtensionsPage> {
  final _scroll = ScrollController();
  final _search = TextEditingController();

  String _query = '';
  String _tab = 'browse'; // 'browse' | 'installed'
  String? _lang;
  bool _loadingRepos = false;
  final List<AidokuRepoIndex> _indexes = [];
  final Map<String, String> _repoErrors = {};
  final Set<String> _busyIds = {};
  String? _statusMessage;

  @override
  void initState() {
    super.initState();
    _search.addListener(() {
      final q = _search.text.trim().toLowerCase();
      if (q != _query) setState(() => _query = q);
    });
    _init();
  }

  Future<void> _init() async {
    await AidokuSources.load();
    await MangaSites.load();
    if (!mounted) return;
    if (AidokuSources.repos.value.isNotEmpty) {
      await _refreshRepos();
    } else if (AidokuSources.installed.value.isNotEmpty) {
      setState(() => _tab = 'installed');
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _refreshRepos() async {
    final repoUrls = AidokuSources.repos.value;
    if (repoUrls.isEmpty) {
      setState(() {
        _indexes.clear();
        _repoErrors.clear();
        _loadingRepos = false;
      });
      return;
    }
    setState(() {
      _loadingRepos = true;
      _repoErrors.clear();
    });
    final loaded = <AidokuRepoIndex>[];
    final errors = <String, String>{};
    await Future.wait(repoUrls.map((url) async {
      try {
        final idx = await AidokuSources.fetchRepoIndex(url);
        loaded.add(idx);
      } catch (e) {
        errors[url] = '$e';
      }
    }));
    if (!mounted) return;
    setState(() {
      _indexes
        ..clear()
        ..addAll(loaded);
      _repoErrors
        ..clear()
        ..addAll(errors);
      _loadingRepos = false;
    });
  }

  Future<void> _addRepoUrl(String rawUrl) async {
    final normalized = AidokuSources.normalizeRepoUrl(rawUrl);
    if (normalized.isEmpty) return;
    await AidokuSources.addRepo(normalized);
    if (!mounted) return;
    setState(() {
      _tab = 'browse';
      _statusMessage = null;
    });
    await _refreshRepos();
  }

  Future<void> _removeRepo(String url) async {
    await AidokuSources.removeRepo(url);
    await _refreshRepos();
  }

  Future<void> _installEntry(AidokuRepoEntry entry) async {
    if (_busyIds.contains(entry.id)) return;
    setState(() {
      _busyIds.add(entry.id);
      _statusMessage = null;
    });
    try {
      final manifest = await AidokuSources.installEntry(entry);
      if (!mounted) return;
      setState(() {
        _statusMessage = 'Installed ${manifest.name} (v${manifest.version})';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage = 'Failed to install ${entry.name}: $e';
      });
    } finally {
      if (mounted) {
        setState(() => _busyIds.remove(entry.id));
      }
    }
  }

  Future<void> _uninstall(AidokuSourceManifest manifest) async {
    if (_busyIds.contains(manifest.id)) return;
    setState(() {
      _busyIds.add(manifest.id);
      _statusMessage = null;
    });
    try {
      await AidokuSources.uninstall(manifest.id);
      if (!mounted) return;
      setState(() {
        _statusMessage = 'Removed ${manifest.name}';
      });
    } finally {
      if (mounted) {
        setState(() => _busyIds.remove(manifest.id));
      }
    }
  }

  Future<void> _showAddRepoSheet() async {
    final ctrl = TextEditingController();
    final phone = Layout.isPhone(context);

    Widget buildBody(BuildContext ctx, StateSetter setSheetState) {
      final alreadyHasCommunity =
          AidokuSources.repos.value.contains(AidokuSources.defaultCommunityRepo);
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Add Aidoku repository',
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w800,
              color: VyseColors.text,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Paste any Aidoku repository URL (index.min.json or site root). Extensions run natively on this device.',
            style: TextStyle(fontSize: 13, color: VyseColors.textDim, height: 1.4),
          ),
          const SizedBox(height: 14),
          VyseSearchField(
            controller: ctrl,
            hint: 'https://example.github.io/sources/index.min.json',
          ),
          if (!alreadyHasCommunity) ...[
            const SizedBox(height: 12),
            PillButton(
              label: 'Use Aidoku Community Sources',
              icon: Icons.auto_awesome_rounded,
              onTap: () {
                Navigator.of(ctx).pop(AidokuSources.defaultCommunityRepo);
              },
            ),
          ],
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              PillButton(
                label: 'Cancel',
                icon: Icons.close_rounded,
                onTap: () => Navigator.of(ctx).pop(),
              ),
              const SizedBox(width: 8),
              PillButton(
                label: 'Add repo',
                icon: Icons.add_rounded,
                primary: true,
                onTap: () {
                  final v = ctrl.text.trim();
                  if (v.isNotEmpty) Navigator.of(ctx).pop(v);
                },
              ),
            ],
          ),
        ],
      );
    }

    String? result;
    if (phone) {
      result = await showModalBottomSheet<String>(
        context: context,
        isScrollControlled: true,
        backgroundColor: VyseColors.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        builder: (ctx) => SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              18,
              18,
              18,
              MediaQuery.viewInsetsOf(ctx).bottom + 20,
            ),
            child: StatefulBuilder(builder: buildBody),
          ),
        ),
      );
    } else {
      result = await showDialog<String>(
        context: context,
        builder: (ctx) => Dialog(
          backgroundColor: VyseColors.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: VyseColors.stroke),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 500),
            child: Padding(
              padding: const EdgeInsets.all(22),
              child: StatefulBuilder(builder: buildBody),
            ),
          ),
        ),
      );
    }
    ctrl.dispose();
    if (result != null && result.trim().isNotEmpty) {
      await _addRepoUrl(result);
    }
  }

  List<AidokuRepoEntry> _allRepoEntries(bool adult) {
    final seen = <String, AidokuRepoEntry>{};
    for (final idx in _indexes) {
      for (final e in idx.entries) {
        if (!adult && e.isNsfw) continue;
        final prev = seen[e.id];
        if (prev == null || e.version > prev.version) {
          seen[e.id] = e;
        }
      }
    }
    final list = seen.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return list;
  }

  @override
  Widget build(BuildContext context) {
    final inset = Layout.inset(context);
    final right = pageRight(context);
    final phone = Layout.isPhone(context);
    final top = Layout.topChrome(context) + (phone ? 12 : 34);

    return ColoredBox(
      color: VyseColors.bg,
      child: Stack(
        children: [
          const Positioned(top: -220, right: -160, child: PageGlow()),
          ValueListenableBuilder<bool>(
            valueListenable: MangaSites.adult,
            builder: (context, adult, _) =>
                ValueListenableBuilder<List<String>>(
              valueListenable: AidokuSources.repos,
              builder: (context, repoUrls, _) =>
                  ValueListenableBuilder<List<AidokuSourceManifest>>(
                valueListenable: AidokuSources.installed,
                builder: (context, installed, _) {
                  final installedById = {for (final m in installed) m.id: m};
                  final allEntries = _allRepoEntries(adult);
                  final entryById = {for (final e in allEntries) e.id: e};

                  final langs = <String>{};
                  for (final e in allEntries) {
                    for (final l in e.languages) {
                      langs.add(l.split('-').first);
                    }
                  }
                  final sortedLangs = langs.toList()..sort();

                  final filteredBrowse = [
                    for (final e in allEntries)
                      if ((_lang == null ||
                              e.languages.any((l) => l.split('-').first == _lang)) &&
                          (_query.isEmpty ||
                              e.name.toLowerCase().contains(_query) ||
                              e.id.toLowerCase().contains(_query)))
                        e,
                  ];

                  final filteredInstalled = [
                    for (final m in installed)
                      if (_query.isEmpty ||
                          m.name.toLowerCase().contains(_query) ||
                          m.id.toLowerCase().contains(_query))
                        m,
                  ];

                  final actions = Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      PillButton(
                        label: 'Add repo',
                        icon: Icons.add_link_rounded,
                        primary: repoUrls.isEmpty,
                        onTap: _showAddRepoSheet,
                      ),
                      if (repoUrls.isNotEmpty)
                        PillButton(
                          label: _loadingRepos ? 'Refreshing…' : 'Refresh',
                          icon: Icons.refresh_rounded,
                          onTap: _loadingRepos ? null : _refreshRepos,
                        ),
                    ],
                  );

                  return PageScrollbar(
                    controller: _scroll,
                    child: CustomScrollView(
                      controller: _scroll,
                      slivers: [
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(inset, top, right, 16),
                          sliver: SliverToBoxAdapter(
                            child: SectionHeader(
                              title: 'Aidoku Extensions',
                              subtitle:
                                  '${installed.length} installed · ${repoUrls.length} ${repoUrls.length == 1 ? 'repository' : 'repositories'}',
                              trailing: phone ? null : actions,
                            ),
                          ),
                        ),
                        if (phone)
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(inset, 0, right, 14),
                            sliver: SliverToBoxAdapter(child: actions),
                          ),
                        if (_statusMessage != null)
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(inset, 0, right, 12),
                            sliver: SliverToBoxAdapter(
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: VyseColors.surface,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(color: VyseColors.stroke),
                                ),
                                child: Text(
                                  _statusMessage!,
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: VyseColors.text,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        if (repoUrls.isNotEmpty)
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(inset, 0, right, 12),
                            sliver: SliverToBoxAdapter(
                              child: Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  for (final url in repoUrls)
                                    _RepoChip(
                                      url: url,
                                      error: _repoErrors[url],
                                      onRemove: () => _removeRepo(url),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(inset, 0, right, 12),
                          sliver: SliverToBoxAdapter(
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                FilterChipPill(
                                  label: 'Installed (${installed.length})',
                                  selected: _tab == 'installed',
                                  onTap: () => setState(() => _tab = 'installed'),
                                ),
                                FilterChipPill(
                                  label: 'Browse (${allEntries.length})',
                                  selected: _tab == 'browse',
                                  onTap: () => setState(() => _tab = 'browse'),
                                ),
                                FilterChipPill(
                                  label: adult ? '18+ shown' : 'Show 18+',
                                  selected: adult,
                                  onTap: () => MangaSites.setAdult(!adult),
                                ),
                              ],
                            ),
                          ),
                        ),
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(inset, 0, right, 14),
                          sliver: SliverToBoxAdapter(
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 620),
                                child: VyseSearchField(
                                  controller: _search,
                                  hint: 'Search Aidoku extensions',
                                ),
                              ),
                            ),
                          ),
                        ),
                        if (_tab == 'browse' && sortedLangs.length > 1)
                          SliverToBoxAdapter(
                            child: SizedBox(
                              height: 34,
                              child: ListView(
                                scrollDirection: Axis.horizontal,
                                padding: EdgeInsets.fromLTRB(inset, 0, right, 0),
                                children: [
                                  FilterChipPill(
                                    label: 'All languages',
                                    selected: _lang == null,
                                    onTap: () => setState(() => _lang = null),
                                  ),
                                  for (final l in sortedLangs) ...[
                                    const SizedBox(width: 8),
                                    FilterChipPill(
                                      label: languageName(l),
                                      selected: _lang == l,
                                      onTap: () => setState(
                                        () => _lang = _lang == l ? null : l,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        if (_tab == 'browse' && sortedLangs.length > 1)
                          const SliverToBoxAdapter(child: SizedBox(height: 16)),
                        if (_tab == 'installed')
                          ..._buildInstalledSlivers(
                            context,
                            filteredInstalled,
                            entryById,
                            inset,
                            right,
                          )
                        else
                          ..._buildBrowseSlivers(
                            context,
                            repoUrls,
                            filteredBrowse,
                            installedById,
                            inset,
                            right,
                          ),
                        const SliverToBoxAdapter(child: SizedBox(height: 48)),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildInstalledSlivers(
    BuildContext context,
    List<AidokuSourceManifest> list,
    Map<String, AidokuRepoEntry> repoEntries,
    double inset,
    double right,
  ) {
    if (list.isEmpty) {
      return [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(inset, 12, right, 24),
          sliver: SliverToBoxAdapter(
            child: EmptyState(
              icon: Icons.extension_rounded,
              title: 'No Aidoku extensions installed',
              body:
                  'Add an Aidoku repository and install any .aix source to browse, search, and read directly in VyseTV.',
              action: (
                'Add Aidoku Community Repo',
                () => _addRepoUrl(AidokuSources.defaultCommunityRepo),
              ),
            ),
          ),
        ),
      ];
    }
    return [
      SliverPadding(
        padding: EdgeInsets.fromLTRB(inset, 0, right, 16),
        sliver: SliverList.separated(
          itemCount: list.length,
          separatorBuilder: (_, _) => const SizedBox(height: 10),
          itemBuilder: (context, i) {
            final m = list[i];
            final remote = repoEntries[m.id];
            final hasUpdate = remote != null && remote.version > m.version;
            final busy = _busyIds.contains(m.id);
            return _ExtensionRow(
              name: m.name,
              subtitle:
                  '${m.languages.map(languageName).join(', ')} · v${m.version} · ${m.id}',
              iconUrl: m.iconUrl,
              nsfw: m.contentRating >= 2,
              trailing: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (hasUpdate)
                    PillButton(
                      label: busy ? 'Updating…' : 'Update v${remote.version}',
                      icon: Icons.system_update_alt_rounded,
                      primary: true,
                      onTap: busy ? null : () => _installEntry(remote),
                    ),
                  PillButton(
                    label: 'Open',
                    icon: Icons.menu_book_rounded,
                    onTap: () => Navigator.of(context).push(
                      ShellRoute(child: MangaPage(aidoku: m)),
                    ),
                  ),
                  PillButton(
                    label: busy ? '…' : 'Remove',
                    icon: Icons.delete_outline_rounded,
                    onTap: busy ? null : () => _uninstall(m),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    ];
  }

  List<Widget> _buildBrowseSlivers(
    BuildContext context,
    List<String> repoUrls,
    List<AidokuRepoEntry> entries,
    Map<String, AidokuSourceManifest> installedById,
    double inset,
    double right,
  ) {
    if (repoUrls.isEmpty) {
      return [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(inset, 12, right, 24),
          sliver: SliverToBoxAdapter(
            child: EmptyState(
              icon: Icons.extension_rounded,
              title: 'Add an Aidoku repository',
              body:
                  'Add the Aidoku Community Sources repository or paste any custom index.min.json URL to browse and install .aix extensions.',
              action: (
                'Add Aidoku Community Repo',
                () => _addRepoUrl(AidokuSources.defaultCommunityRepo),
              ),
            ),
          ),
        ),
      ];
    }
    if (_loadingRepos && entries.isEmpty) {
      return [
        SliverPadding(
          padding: const EdgeInsets.all(40),
          sliver: SliverToBoxAdapter(
            child: Center(
              child: CircularProgressIndicator(color: VyseColors.accent),
            ),
          ),
        ),
      ];
    }
    if (entries.isEmpty) {
      return [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(inset, 12, right, 24),
          sliver: SliverToBoxAdapter(
            child: EmptyState(
              icon: Icons.search_off_rounded,
              title: 'No matching extensions',
              body: _repoErrors.isNotEmpty
                  ? 'Could not load repository index. Check your connection and tap Refresh.'
                  : 'Try another search query or language filter.',
            ),
          ),
        ),
      ];
    }
    return [
      SliverPadding(
        padding: EdgeInsets.fromLTRB(inset, 0, right, 16),
        sliver: SliverList.separated(
          itemCount: entries.length,
          separatorBuilder: (_, _) => const SizedBox(height: 10),
          itemBuilder: (context, i) {
            final e = entries[i];
            final local = installedById[e.id];
            final busy = _busyIds.contains(e.id);
            final hasUpdate = local != null && e.version > local.version;
            return _ExtensionRow(
              name: e.name,
              subtitle:
                  '${e.languages.map(languageName).join(', ')} · v${e.version} · ${e.id}',
              iconUrl: e.iconUrl,
              nsfw: e.isNsfw,
              trailing: Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (local == null)
                    PillButton(
                      label: busy ? 'Installing…' : 'Install',
                      icon: Icons.download_rounded,
                      primary: true,
                      onTap: busy ? null : () => _installEntry(e),
                    )
                  else if (hasUpdate)
                    PillButton(
                      label: busy ? 'Updating…' : 'Update',
                      icon: Icons.system_update_alt_rounded,
                      primary: true,
                      onTap: busy ? null : () => _installEntry(e),
                    )
                  else
                    PillButton(
                      label: 'Open',
                      icon: Icons.menu_book_rounded,
                      onTap: () => Navigator.of(context).push(
                        ShellRoute(child: MangaPage(aidoku: local)),
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    ];
  }
}

class _RepoChip extends StatelessWidget {
  const _RepoChip({
    required this.url,
    required this.error,
    required this.onRemove,
  });

  final String url;
  final String? error;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final host = Uri.tryParse(url)?.host ?? url;
    final errColor = VyseColors.scheme.error;
    return Pressable(
      onTap: onRemove,
      tooltip: 'Remove repository $host',
      focusRadius: 999,
      builder: (context, hovered, pressed) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: hovered ? VyseColors.surfaceHi : VyseColors.surface,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: error != null ? errColor : VyseColors.stroke,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              error != null ? Icons.error_outline_rounded : Icons.link_rounded,
              size: 14,
              color: error != null ? errColor : VyseColors.accent,
            ),
            const SizedBox(width: 6),
            Text(
              host,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: VyseColors.text,
              ),
            ),
            const SizedBox(width: 6),
            Icon(Icons.close_rounded, size: 14, color: VyseColors.textDim),
          ],
        ),
      ),
    );
  }
}

class _ExtensionRow extends StatelessWidget {
  const _ExtensionRow({
    required this.name,
    required this.subtitle,
    required this.iconUrl,
    required this.nsfw,
    required this.trailing,
  });

  final String name;
  final String subtitle;
  final String? iconUrl;
  final bool nsfw;
  final Widget trailing;

  @override
  Widget build(BuildContext context) {
    final phone = Layout.isPhone(context);
    final info = Row(
      children: [
        _ExtensionIcon(name: name, iconUrl: iconUrl),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: VyseColors.text,
                      ),
                    ),
                  ),
                  if (nsfw) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: VyseColors.scheme.error.withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '18+',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: VyseColors.scheme.error,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 3),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  color: VyseColors.textDim,
                ),
              ),
            ],
          ),
        ),
      ],
    );

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: VyseColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: VyseColors.stroke),
      ),
      child: phone
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                info,
                const SizedBox(height: 12),
                trailing,
              ],
            )
          : Row(
              children: [
                Expanded(child: info),
                const SizedBox(width: 12),
                trailing,
              ],
            ),
    );
  }
}

class _ExtensionIcon extends StatelessWidget {
  const _ExtensionIcon({required this.name, required this.iconUrl});
  final String name;
  final String? iconUrl;

  @override
  Widget build(BuildContext context) {
    final letter = name.isNotEmpty ? name[0].toUpperCase() : '?';
    final fallback = Container(
      width: 42,
      height: 42,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: VyseColors.surfaceHi,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: VyseColors.stroke),
      ),
      child: Text(
        letter,
        style: TextStyle(
          fontSize: 17,
          fontWeight: FontWeight.w800,
          color: VyseColors.accent,
        ),
      ),
    );
    if (iconUrl == null || iconUrl!.isEmpty) return fallback;
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: CachedNetworkImage(
        imageUrl: iconUrl!,
        width: 42,
        height: 42,
        fit: BoxFit.cover,
        errorWidget: (_, _, _) => fallback,
        placeholder: (_, _) => fallback,
      ),
    );
  }
}

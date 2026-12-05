import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/layout.dart';
import '../../core/theme.dart';
import '../../data/manga/manga_folders.dart';
import '../../data/manga/manga_library.dart';
import '../../data/manga/manga_source_match.dart';
import '../../models/manga/manga.dart';
import '../../widgets/common.dart';
import '../../widgets/section_chrome.dart';

/// Shows [child] as a swipeable keyboard-aware bottom sheet on phones, or a centered dialog on
/// tablets, desktops, and TVs.
Future<T?> _showAdaptiveModal<T>(
  BuildContext context, {
  required double maxWidth,
  required Widget Function(bool asSheet) builder,
}) {
  if (Layout.isPhone(context)) {
    return showModalBottomSheet<T>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: VyseColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
        child: SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * .88),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Center(
                  child: Container(
                    margin: const EdgeInsets.only(top: 10),
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: VyseColors.ink.withValues(alpha: .2),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                Flexible(child: builder(true)),
              ],
            ),
          ),
        ),
      ),
    );
  }
  return showDialog<T>(
    context: context,
    useRootNavigator: true,
    barrierColor: Colors.black.withValues(alpha: .65),
    builder: (ctx) {
      final size = MediaQuery.sizeOf(ctx);
      return Dialog(
        backgroundColor: VyseColors.surface,
        insetPadding: EdgeInsets.symmetric(horizontal: size.width < 540 ? 14 : 24, vertical: 24),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: VyseColors.stroke),
        ),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: size.height * .82),
          child: builder(false),
        ),
      );
    },
  );
}

/// Opens the interactive source switcher for [manga], letting the user pick which VyseTV manga
/// source provides chapters for this series (while keeping all folders, favorites, and reading
/// progress intact). Returns `true` when the linked source changed.
Future<bool> openMangaSourcePicker(BuildContext context, Manga manga) async {
  final changed = await _showAdaptiveModal<bool>(
    context,
    maxWidth: 560,
    builder: (asSheet) => _MangaSourcePickerDialog(manga: manga, asSheet: asSheet),
  );
  return changed == true;
}

/// Opens a clean folder-assignment dialog/sheet for [manga], with inline folder creation.
Future<void> openMangaFoldersSheet(BuildContext context, Manga manga) => _showAdaptiveModal<void>(
      context,
      maxWidth: 440,
      builder: (asSheet) => _AssignFoldersDialog(manga: manga, asSheet: asSheet),
    );

/// Opens the folder manager (create, rename, reorder with ↑/↓, and delete folders).
Future<void> openManageFoldersDialog(BuildContext context) => _showAdaptiveModal<void>(
      context,
      maxWidth: 480,
      builder: (asSheet) => _ManageFoldersDialog(asSheet: asSheet),
    );

// ───────── Source Switcher Dialog ─────────

class _MangaSourcePickerDialog extends StatefulWidget {
  const _MangaSourcePickerDialog({required this.manga, required this.asSheet});
  final Manga manga;
  final bool asSheet;

  @override
  State<_MangaSourcePickerDialog> createState() => _MangaSourcePickerDialogState();
}

class _MangaSourcePickerDialogState extends State<_MangaSourcePickerDialog> {
  late final _searchCtrl = TextEditingController(text: widget.manga.title);
  Timer? _debounce;
  List<MangaSourceCandidate> _results = const [];
  bool _searching = false;
  int _gen = 0;

  String _lastObservedQuery = '';

  @override
  void initState() {
    super.initState();
    _lastObservedQuery = widget.manga.title.trim();
    _searchCtrl.addListener(_handleTextChanged);
    _runSearch(widget.manga.title);
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchCtrl.removeListener(_handleTextChanged);
    _searchCtrl.dispose();
    super.dispose();
  }

  void _handleTextChanged() {
    final trimmed = _searchCtrl.text.trim();
    if (trimmed == _lastObservedQuery) return;
    _lastObservedQuery = trimmed;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 420), () => _runSearch(trimmed));
  }

  Future<void> _runSearch(String raw) async {
    final q = raw.trim();
    final gen = ++_gen;
    if (q.isEmpty) {
      setState(() {
        _results = const [];
        _searching = false;
      });
      return;
    }
    setState(() {
      _searching = true;
      _results = const [];
    });
    final finalHits = await MangaSourceMatch.searchCandidates(
      q,
      targetAuthor: widget.manga.author,
      fastOnly: false,
      onProgress: (partial) {
        if (mounted && gen == _gen) {
          setState(() => _results = partial);
        }
      },
    );
    if (!mounted || gen != _gen) return;
    setState(() {
      _results = finalHits;
      _searching = false;
    });
  }

  Future<void> _pick(MangaSourceCandidate c) async {
    await MangaSourceMatch.linkSource(widget.manga, c.manga);
    if (!mounted) return;
    Navigator.pop(context, true);
    showToast(
      context,
      Text(
        'Reading from ${c.sourceName}',
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
      icon: Icons.swap_horiz_rounded,
    );
  }

  @override
  Widget build(BuildContext context) {
    final hPad = widget.asSheet ? 16.0 : 20.0;
    final activeTarget = MangaFavorites.linkedOf(widget.manga.id) ??
        (MangaSourceMatch.isImported(widget.manga.id) ? null : widget.manga);
    final currentLabel = MangaSourceMatch.sourceLabelOf(widget.manga);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 16, 10, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Switch Source', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                    const SizedBox(height: 4),
                    Text(
                      activeTarget == null
                          ? 'Pick a VyseTV source for "${widget.manga.title}"'
                          : 'Current source: $currentLabel · Progress and folders stay synced',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: VyseColors.textDim),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Close',
                onPressed: () => Navigator.pop(context, false),
                icon: Icon(Icons.close_rounded, size: 20, color: VyseColors.textDim),
              ),
            ],
          ),
        ),
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 14),
          child: VyseSearchField(
            controller: _searchCtrl,
            hint: 'Search title across sources (e.g. English or Romaji title)',
            busy: _searching && _results.isEmpty,
            onSubmit: _runSearch,
          ),
        ),
        if (_searching && _results.isNotEmpty)
          SizedBox(
            height: 2,
            child: LinearProgressIndicator(
              color: VyseColors.accent,
              backgroundColor: VyseColors.ink.withValues(alpha: .06),
            ),
          )
        else
          Container(height: 1, color: VyseColors.stroke),
        Flexible(
          child: _results.isEmpty && _searching
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 42),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox.square(
                        dimension: 24,
                        child: CircularProgressIndicator(strokeWidth: 2, color: VyseColors.accent),
                      ),
                      const SizedBox(height: 12),
                      Text('Searching VyseTV sources…', style: TextStyle(fontSize: 13, color: VyseColors.textDim)),
                    ],
                  ),
                )
              : _results.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 38, horizontal: 24),
                      child: Text(
                        'No matches found yet. Try searching an alternate or English title above.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 13, color: VyseColors.textDim, height: 1.45),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      itemCount: _results.length,
                      separatorBuilder: (_, _) =>
                          Container(height: 1, margin: EdgeInsets.symmetric(horizontal: hPad), color: VyseColors.stroke),
                      itemBuilder: (_, i) {
                        final c = _results[i];
                        final isSelected = activeTarget?.id == c.manga.id;
                        return _CandidateRow(
                          candidate: c,
                          selected: isSelected,
                          onTap: () => _pick(c),
                        );
                      },
                    ),
        ),
      ],
    );
  }
}

class _CandidateRow extends StatelessWidget {
  const _CandidateRow({
    required this.candidate,
    required this.selected,
    required this.onTap,
  });

  final MangaSourceCandidate candidate;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final m = candidate.manga;
    final sub = [
      candidate.sourceName,
      if (m.author != null && m.author!.isNotEmpty) m.author!,
      if (m.year != null && m.year!.isNotEmpty) m.year!,
    ].join('  ·  ');

    return Pressable(
      onTap: onTap,
      builder: (context, hovered, _) => ColoredBox(
        color: hovered
            ? VyseColors.ink.withValues(alpha: .07)
            : (selected ? VyseColors.accent.withValues(alpha: .08) : Colors.transparent),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
          child: Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: SizedBox(
                  width: 40,
                  height: 58,
                  child: NetImage(url: m.cover, fallback: Icons.menu_book_rounded),
                ),
              ),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      m.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: selected ? VyseColors.accent : VyseColors.textDim),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              if (selected)
                Icon(Icons.check_circle_rounded, size: 20, color: VyseColors.accent)
              else
                Icon(Icons.chevron_right_rounded, size: 20, color: VyseColors.textFaint),
            ],
          ),
        ),
      ),
    );
  }
}

// ───────── Assign Manga to Folders Dialog ─────────

class _AssignFoldersDialog extends StatefulWidget {
  const _AssignFoldersDialog({required this.manga, required this.asSheet});
  final Manga manga;
  final bool asSheet;

  @override
  State<_AssignFoldersDialog> createState() => _AssignFoldersDialogState();
}

class _AssignFoldersDialogState extends State<_AssignFoldersDialog> {
  late Set<String> _picked = {...MangaFavorites.foldersOf(widget.manga.id)};
  final _newCtrl = TextEditingController();
  bool _creating = false;

  @override
  void initState() {
    super.initState();
    MangaFolders.load().then((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _newCtrl.dispose();
    super.dispose();
  }

  Future<void> _addFolder() async {
    final name = _newCtrl.text.trim();
    if (name.isEmpty) return;
    final created = await MangaFolders.create(name);
    _newCtrl.clear();
    if (!mounted) return;
    setState(() {
      _picked.add(created.id);
      _creating = false;
    });
  }

  Future<void> _save() async {
    final folders = MangaFolders.items.value;
    final orderedIds = [for (final f in folders) if (_picked.contains(f.id)) f.id];
    final orderedNames = [for (final f in folders) if (_picked.contains(f.id)) f.name];
    await MangaFavorites.setFolders(widget.manga, orderedIds, folderNames: orderedNames);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final hPad = widget.asSheet ? 16.0 : 20.0;
    return ValueListenableBuilder<List<MangaFolder>>(
      valueListenable: MangaFolders.items,
      builder: (context, folders, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 16, 10, 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Folders', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 3),
                      Text(
                        widget.manga.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.5, color: VyseColors.textDim),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Close',
                  onPressed: () => Navigator.pop(context),
                  icon: Icon(Icons.close_rounded, size: 20, color: VyseColors.textDim),
                ),
              ],
            ),
          ),
          Container(height: 1, color: VyseColors.stroke),
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(hPad - 4, 10, hPad - 4, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (folders.isEmpty && !_creating)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 18),
                      child: Text(
                        'No folders yet. Create your first folder below.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 13, color: VyseColors.textDim),
                      ),
                    ),
                  for (final f in folders)
                    CheckboxListTile(
                      value: _picked.contains(f.id),
                      onChanged: (v) => setState(() {
                        if (v == true) {
                          _picked.add(f.id);
                        } else {
                          _picked.remove(f.id);
                        }
                      }),
                      activeColor: VyseColors.accent,
                      checkColor: VyseColors.onAccent,
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(f.name, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                    ),
                  if (_creating) ...[
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _newCtrl,
                            maxLength: 48,
                            onSubmitted: (_) => _addFolder(),
                            decoration: InputDecoration(
                              hintText: 'Folder name (e.g. Reading)',
                              counterText: '',
                              isDense: true,
                              filled: true,
                              fillColor: VyseColors.ink.withValues(alpha: .05),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor: VyseColors.accent,
                            foregroundColor: VyseColors.onAccent,
                          ),
                          onPressed: _addFolder,
                          child: const Text('Add', style: TextStyle(fontWeight: FontWeight.w700)),
                        ),
                      ],
                    ),
                  ] else
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: () => setState(() => _creating = true),
                        icon: const Icon(Icons.add_rounded, size: 18),
                        label: const Text('New folder'),
                      ),
                    ),
                ],
              ),
            ),
          ),
          Container(height: 1, color: VyseColors.stroke),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(
              children: [
                if (MangaFavorites.has(widget.manga))
                  TextButton(
                    style: TextButton.styleFrom(foregroundColor: VyseColors.alert),
                    onPressed: () async {
                      await MangaFavorites.removeFromLibrary(widget.manga.id);
                      if (context.mounted) Navigator.pop(context);
                    },
                    child: const Text('Remove'),
                  ),
                const Spacer(),
                TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
                const SizedBox(width: 8),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: VyseColors.accent,
                    foregroundColor: VyseColors.onAccent,
                  ),
                  onPressed: _save,
                  child: const Text('Save', style: TextStyle(fontWeight: FontWeight.w800)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ───────── Manage Folders Dialog ─────────

class _ManageFoldersDialog extends StatefulWidget {
  const _ManageFoldersDialog({required this.asSheet});
  final bool asSheet;

  @override
  State<_ManageFoldersDialog> createState() => _ManageFoldersDialogState();
}

class _ManageFoldersDialogState extends State<_ManageFoldersDialog> {
  final _newCtrl = TextEditingController();
  String? _renamingId;
  final _renameCtrl = TextEditingController();

  @override
  void dispose() {
    _newCtrl.dispose();
    _renameCtrl.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    final name = _newCtrl.text.trim();
    if (name.isEmpty) return;
    await MangaFolders.create(name);
    _newCtrl.clear();
  }

  Future<void> _commitRename(String id) async {
    final name = _renameCtrl.text.trim();
    if (name.isNotEmpty) {
      await MangaFolders.rename(id, name);
    }
    if (mounted) setState(() => _renamingId = null);
  }

  @override
  Widget build(BuildContext context) {
    final hPad = widget.asSheet ? 16.0 : 20.0;
    const compactBtn = BoxConstraints(minWidth: 34, minHeight: 34);
    return ValueListenableBuilder<List<MangaFolder>>(
      valueListenable: MangaFolders.items,
      builder: (context, folders, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 16, 10, 12),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('Manage Folders', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                      const SizedBox(height: 3),
                      Text(
                        folders.isEmpty
                            ? 'Organise your manga library into custom tabs'
                            : '${folders.length} ${folders.length == 1 ? 'folder' : 'folders'} · Synced with your Vyse account',
                        style: TextStyle(fontSize: 12.5, color: VyseColors.textDim),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Done',
                  onPressed: () => Navigator.pop(context),
                  icon: Icon(Icons.close_rounded, size: 20, color: VyseColors.textDim),
                ),
              ],
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 14),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _newCtrl,
                    maxLength: 48,
                    onSubmitted: (_) => _create(),
                    decoration: InputDecoration(
                      hintText: 'New folder name…',
                      counterText: '',
                      isDense: true,
                      filled: true,
                      fillColor: VyseColors.ink.withValues(alpha: .05),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: VyseColors.accent,
                    foregroundColor: VyseColors.onAccent,
                  ),
                  onPressed: _create,
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: const Text('Create', style: TextStyle(fontWeight: FontWeight.w800)),
                ),
              ],
            ),
          ),
          Container(height: 1, color: VyseColors.stroke),
          Flexible(
            child: folders.isEmpty
                ? Padding(
                    padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 24),
                    child: Text(
                      'No folders yet. Create one above or import a Mihon backup.',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13, color: VyseColors.textDim),
                    ),
                  )
                : ListView.separated(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    itemCount: folders.length,
                    separatorBuilder: (_, _) => Container(
                      height: 1,
                      margin: EdgeInsets.symmetric(horizontal: hPad),
                      color: VyseColors.stroke,
                    ),
                    itemBuilder: (_, i) {
                      final f = folders[i];
                      final count = MangaFolders.seriesIn(f.id).length;
                      final isRenaming = _renamingId == f.id;
                      return Padding(
                        padding: EdgeInsets.symmetric(horizontal: hPad - 2, vertical: 6),
                        child: isRenaming
                            ? Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller: _renameCtrl,
                                      maxLength: 48,
                                      onSubmitted: (_) => _commitRename(f.id),
                                      decoration: InputDecoration(
                                        counterText: '',
                                        isDense: true,
                                        filled: true,
                                        fillColor: VyseColors.ink.withValues(alpha: .06),
                                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: 'Save name',
                                    constraints: compactBtn,
                                    padding: const EdgeInsets.all(6),
                                    onPressed: () => _commitRename(f.id),
                                    icon: Icon(Icons.check_rounded, color: VyseColors.accent),
                                  ),
                                  IconButton(
                                    tooltip: 'Cancel',
                                    constraints: compactBtn,
                                    padding: const EdgeInsets.all(6),
                                    onPressed: () => setState(() => _renamingId = null),
                                    icon: Icon(Icons.close_rounded, color: VyseColors.textDim),
                                  ),
                                ],
                              )
                            : Row(
                                children: [
                                  Icon(Icons.folder_rounded, size: 19, color: VyseColors.accent),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          f.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                                        ),
                                        Text(
                                          '$count series',
                                          style: TextStyle(fontSize: 11.5, color: VyseColors.textDim),
                                        ),
                                      ],
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: 'Move up',
                                    constraints: compactBtn,
                                    padding: const EdgeInsets.all(5),
                                    visualDensity: VisualDensity.compact,
                                    onPressed: i > 0 ? () => MangaFolders.move(f.id, -1) : null,
                                    icon: const Icon(Icons.keyboard_arrow_up_rounded, size: 20),
                                  ),
                                  IconButton(
                                    tooltip: 'Move down',
                                    constraints: compactBtn,
                                    padding: const EdgeInsets.all(5),
                                    visualDensity: VisualDensity.compact,
                                    onPressed: i < folders.length - 1 ? () => MangaFolders.move(f.id, 1) : null,
                                    icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 20),
                                  ),
                                  IconButton(
                                    tooltip: 'Rename',
                                    constraints: compactBtn,
                                    padding: const EdgeInsets.all(5),
                                    visualDensity: VisualDensity.compact,
                                    onPressed: () => setState(() {
                                      _renamingId = f.id;
                                      _renameCtrl.text = f.name;
                                    }),
                                    icon: Icon(Icons.edit_outlined, size: 18, color: VyseColors.textDim),
                                  ),
                                  IconButton(
                                    tooltip: 'Delete folder',
                                    constraints: compactBtn,
                                    padding: const EdgeInsets.all(5),
                                    visualDensity: VisualDensity.compact,
                                    onPressed: () => MangaFolders.delete(f.id),
                                    icon: const Icon(Icons.delete_outline_rounded, size: 18, color: VyseColors.alert),
                                  ),
                                ],
                              ),
                      );
                    },
                  ),
          ),
          Container(height: 1, color: VyseColors.stroke),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Align(
              alignment: Alignment.centerRight,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: VyseColors.accent,
                  foregroundColor: VyseColors.onAccent,
                ),
                onPressed: () => Navigator.pop(context),
                child: const Text('Done', style: TextStyle(fontWeight: FontWeight.w800)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

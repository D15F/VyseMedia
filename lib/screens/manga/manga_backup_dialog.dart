import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../core/layout.dart';
import '../../core/theme.dart';
import '../../data/manga/backup_file_io.dart';
import '../../data/manga/manga_folders.dart';
import '../../data/manga/manga_library.dart';
import '../../widgets/common.dart';

/// Opens the Mihon / Tachiyomi backup hub (a full-width bottom sheet on phones, a centered dialog
/// on tablets, desktops, and TVs).
Future<MihonImportResult?> openMangaBackupDialog(BuildContext context) async {
  final phone = Layout.isPhone(context);
  final res = phone
      ? await showModalBottomSheet<MihonImportResult>(
          context: context,
          useRootNavigator: true,
          isScrollControlled: true,
          useSafeArea: true,
          backgroundColor: VyseColors.surface,
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
          ),
          builder: (_) => const _MangaBackupDialog(asSheet: true),
        )
      : await showDialog<MihonImportResult>(
          context: context,
          useRootNavigator: true,
          barrierColor: Colors.black.withValues(alpha: .65),
          builder: (_) => const _MangaBackupDialog(asSheet: false),
        );
  if (res != null && context.mounted) {
    final parts = <String>[
      if (res.seriesImported > 0) '${res.seriesImported} series',
      if (res.foldersImported > 0) '${res.foldersImported} ${res.foldersImported == 1 ? 'folder' : 'folders'}',
      if (res.progressImported > 0) '${res.progressImported} in history',
    ];
    showToast(
      context,
      Text(
        parts.isEmpty ? 'Backup imported' : 'Imported ${parts.join(', ')}',
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
      icon: Icons.download_done_rounded,
    );
  }
  return res;
}

enum _BackupStep { hub, browseLocal, fromUrl, preview }

class _MangaBackupDialog extends StatefulWidget {
  const _MangaBackupDialog({required this.asSheet});
  final bool asSheet;

  @override
  State<_MangaBackupDialog> createState() => _MangaBackupDialogState();
}

class _MangaBackupDialogState extends State<_MangaBackupDialog> {
  _BackupStep _step = _BackupStep.hub;
  bool _busy = false;
  String? _error;

  // Preview state
  MihonImportPlan? _plan;
  bool _importLibrary = true;
  bool _importProgress = true;
  bool _replaceExisting = false;

  // URL state
  final _urlCtrl = TextEditingController();

  // Local folder browser state
  Directory? _currentDir;
  List<Directory> _subFolders = const [];
  List<File> _files = const [];
  bool _loadingDir = false;

  @override
  void initState() {
    super.initState();
    MangaFolders.load();
    MangaFavorites.load();
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickSystemFile() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final picked = await BackupFileIo.pickSystemFile();
      if (!mounted) return;
      if (picked == null) {
        setState(() => _busy = false);
        return;
      }
      await _loadPlan(picked);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = "Couldn't read backup file: $e";
        });
      }
    }
  }

  Future<void> _openLocalBrowser() async {
    setState(() {
      _step = _BackupStep.browseLocal;
      _error = null;
      _loadingDir = true;
    });
    final start = _currentDir ?? await BackupFileIo.defaultBackupDirectory();
    await _enterDir(start);
  }

  Future<void> _enterDir(Directory dir) async {
    setState(() {
      _currentDir = dir;
      _loadingDir = true;
      _error = null;
    });
    final listed = await BackupFileIo.listDirectory(dir);
    if (!mounted) return;
    setState(() {
      _subFolders = listed.folders;
      _files = listed.files;
      _loadingDir = false;
    });
  }

  Future<void> _pickLocalFile(File f) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final picked = await BackupFileIo.readLocalPath(f.path);
      if (!mounted) return;
      await _loadPlan(picked);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = "Couldn't open ${p.basename(f.path)}: $e";
        });
      }
    }
  }

  Future<void> _fetchFromUrl() async {
    final raw = _urlCtrl.text.trim();
    if (raw.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final picked = await BackupFileIo.fetchUrl(raw);
      if (!mounted) return;
      await _loadPlan(picked);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = "Couldn't download backup: $e";
        });
      }
    }
  }

  Future<void> _loadPlan(PickedBackupFile file) async {
    final plan = await MihonBackupService.plan(file.bytes, fileName: file.name);
    if (!mounted) return;
    setState(() {
      _plan = plan;
      _importLibrary = plan.librarySeriesCount > 0 || plan.folderNames.isNotEmpty;
      _importProgress = plan.progressSeriesCount > 0;
      _replaceExisting = false;
      _step = _BackupStep.preview;
      _busy = false;
      _error = null;
    });
  }

  Future<void> _applyImport() async {
    final plan = _plan;
    if (plan == null || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await MihonBackupService.apply(
        plan,
        importLibraryAndFolders: _importLibrary,
        importProgress: _importProgress,
        replaceExisting: _replaceExisting,
      );
      if (mounted) Navigator.pop(context, result);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Import failed: $e';
        });
      }
    }
  }

  Future<void> _exportBackup() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final bytes = await MihonBackupService.export();
      final now = DateTime.now();
      final stamp =
          '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
      final fileName = 'vysetv_manga_$stamp.tachibk';
      final savedWhere = await BackupFileIo.saveBackupFile(fileName, bytes);
      if (!mounted) return;
      setState(() => _busy = false);
      if (savedWhere == null) return;
      Navigator.pop(context);
      showToast(
        context,
        Text(
          'Saved backup to $savedWhere',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
        icon: Icons.check_circle_outline_rounded,
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Export failed: $e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.asSheet)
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
        _header(),
        Container(height: 1, color: VyseColors.stroke),
        Flexible(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(widget.asSheet ? 16 : 20, 16, widget.asSheet ? 16 : 20, 16),
            child: switch (_step) {
              _BackupStep.hub => _buildHub(),
              _BackupStep.browseLocal => _buildLocalBrowser(),
              _BackupStep.fromUrl => _buildUrlStep(),
              _BackupStep.preview => _buildPreview(),
            },
          ),
        ),
        if (_busy)
          SizedBox(
            height: 3,
            child: LinearProgressIndicator(
              color: VyseColors.accent,
              backgroundColor: VyseColors.ink.withValues(alpha: .08),
            ),
          ),
        Container(height: 1, color: VyseColors.stroke),
        _footer(),
      ],
    );

    if (widget.asSheet) {
      return Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: size.height * .88),
            child: content,
          ),
        ),
      );
    }

    return Dialog(
      backgroundColor: VyseColors.surface,
      insetPadding: EdgeInsets.symmetric(horizontal: size.width < 520 ? 14 : 24, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: VyseColors.stroke),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 500, maxHeight: size.height * .84),
        child: content,
      ),
    );
  }

  Widget _header() {
    final (title, subtitle) = switch (_step) {
      _BackupStep.hub => (
          'Mihon / Tachiyomi Backup',
          'Import folders, series and reading progress — or export your library.',
        ),
      _BackupStep.browseLocal => (
          'Browse Backup Files',
          _currentDir?.path ?? 'Select a .tachibk, .proto.gz, or .json file',
        ),
      _BackupStep.fromUrl => (
          'Import Backup from Link',
          'Paste a direct link to a .tachibk, .proto.gz, or .json backup',
        ),
      _BackupStep.preview => (
          'Import Backup',
          _plan?.fileName ?? 'Review backup contents',
        ),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 12, 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, color: VyseColors.textDim, height: 1.35),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Close',
            onPressed: _busy ? null : () => Navigator.pop(context),
            icon: Icon(Icons.close_rounded, size: 20, color: VyseColors.textDim),
          ),
        ],
      ),
    );
  }

  Widget _buildHub() {
    final favCount = MangaFavorites.items.value.length;
    final folderCount = MangaFolders.items.value.length;
    final exportSub = favCount == 0 && folderCount == 0
        ? 'Save a .tachibk archive once you add manga or folders'
        : 'Export $favCount ${favCount == 1 ? 'series' : 'series'} and $folderCount ${folderCount == 1 ? 'folder' : 'folders'} to .tachibk';

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (BackupFileIo.hasSystemPicker) ...[
          _ActionTile(
            icon: Icons.file_open_rounded,
            title: 'Choose backup file…',
            subtitle: 'Supports .tachibk, .proto.gz, .json.gz, and .json',
            accent: true,
            onTap: _busy ? null : _pickSystemFile,
          ),
          const SizedBox(height: 10),
        ],
        _ActionTile(
          icon: Icons.folder_open_rounded,
          title: 'Browse device folders',
          subtitle: 'Pick a backup from Downloads or Documents with remote or mouse',
          onTap: _busy ? null : _openLocalBrowser,
        ),
        const SizedBox(height: 10),
        _ActionTile(
          icon: Icons.link_rounded,
          title: 'Import from link',
          subtitle: 'Download a backup file from an http:// or https:// URL',
          onTap: _busy
              ? null
              : () => setState(() {
                    _step = _BackupStep.fromUrl;
                    _error = null;
                  }),
        ),
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 14),
          child: Divider(height: 1),
        ),
        _ActionTile(
          icon: Icons.ios_share_rounded,
          title: 'Export .tachibk backup',
          subtitle: exportSub,
          onTap: _busy || (favCount == 0 && folderCount == 0) ? null : _exportBackup,
        ),
        if (_error != null) _errorBanner(),
      ],
    );
  }

  Widget _buildLocalBrowser() {
    final dir = _currentDir;
    final parent = dir?.parent;
    final canUp = dir != null && parent != null && parent.path != dir.path;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (canUp) ...[
          _BrowserRow(
            icon: Icons.arrow_upward_rounded,
            label: '.. (Parent folder)',
            subtitle: parent.path,
            onTap: _loadingDir || _busy ? null : () => _enterDir(parent),
          ),
          const SizedBox(height: 6),
        ],
        if (_loadingDir)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 28),
            child: Center(
              child: SizedBox.square(
                dimension: 22,
                child: CircularProgressIndicator(strokeWidth: 2, color: VyseColors.accent),
              ),
            ),
          )
        else if (_subFolders.isEmpty && _files.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Text(
              'No backup files (.tachibk, .gz, .json) or subfolders found here.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: VyseColors.textDim),
            ),
          )
        else ...[
          for (final f in _files) ...[
            _BrowserRow(
              icon: Icons.inventory_2_rounded,
              label: p.basename(f.path),
              highlight: true,
              onTap: _busy ? null : () => _pickLocalFile(f),
            ),
            const SizedBox(height: 6),
          ],
          for (final sub in _subFolders) ...[
            _BrowserRow(
              icon: Icons.folder_rounded,
              label: p.basename(sub.path),
              onTap: _busy ? null : () => _enterDir(sub),
            ),
            const SizedBox(height: 6),
          ],
        ],
        if (_error != null) _errorBanner(),
      ],
    );
  }

  Widget _buildUrlStep() => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _urlCtrl,
            enabled: !_busy,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.go,
            onSubmitted: (_) => _fetchFromUrl(),
            style: TextStyle(fontSize: 14, color: VyseColors.text),
            decoration: InputDecoration(
              labelText: 'Backup file URL',
              hintText: 'https://example.com/mihon_backup.tachibk',
              filled: true,
              fillColor: VyseColors.ink.withValues(alpha: .05),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: VyseColors.stroke),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide(color: VyseColors.stroke),
              ),
            ),
          ),
          if (_error != null) _errorBanner(),
        ],
      );

  Widget _buildPreview() {
    final p = _plan!;
    if (p.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Text(
          'This backup contains no manga series, folders, or reading history.',
          style: TextStyle(fontSize: 13.5, color: VyseColors.textDim),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: VyseColors.ink.withValues(alpha: .04),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: VyseColors.stroke),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                [
                  '${p.librarySeriesCount} library series',
                  '${p.folderNames.length} ${p.folderNames.length == 1 ? 'folder' : 'folders'}',
                  if (p.progressSeriesCount > 0) '${p.progressSeriesCount} with progress',
                ].join('  ·  '),
                style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700),
              ),
              if (p.folderNames.isNotEmpty) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final name in p.folderNames.take(12))
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10),
                          color: VyseColors.accent.withValues(alpha: .14),
                        ),
                        child: Text(
                          name,
                          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: VyseColors.accent),
                        ),
                      ),
                    if (p.folderNames.length > 12)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          '+${p.folderNames.length - 12} more',
                          style: TextStyle(fontSize: 11.5, color: VyseColors.textDim),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (p.librarySeriesCount > 0 || p.folderNames.isNotEmpty)
          _optionCheck(
            title: 'Folders & Library',
            subtitle: p.folderNames.isEmpty
                ? 'Add ${p.librarySeriesCount} series to your library'
                : 'Import ${p.folderNames.length} ${p.folderNames.length == 1 ? 'folder' : 'folders'} and ${p.librarySeriesCount} series (synced with your Vyse account)',
            value: _importLibrary,
            onChanged: (v) => setState(() => _importLibrary = v),
          ),
        if (p.progressSeriesCount > 0)
          _optionCheck(
            title: 'Reading Progress & History',
            subtitle:
                '${p.progressSeriesCount} series with read chapters and page positions${p.historyOnlyCount > 0 ? ' (including ${p.historyOnlyCount} history-only)' : ''}',
            value: _importProgress,
            onChanged: (v) => setState(() => _importProgress = v),
          ),
        _optionCheck(
          title: 'Replace existing library',
          subtitle: _replaceExisting
              ? 'Clears current VyseTV manga folders and favorites before importing'
              : 'Off: merges cleanly with your current library and keeps newer progress',
          value: _replaceExisting,
          onChanged: (v) => setState(() => _replaceExisting = v),
        ),
        if (_error != null) _errorBanner(),
      ],
    );
  }

  Widget _optionCheck({
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) =>
      CheckboxListTile(
        value: value,
        onChanged: _busy ? null : (v) => onChanged(v ?? false),
        activeColor: VyseColors.accent,
        checkColor: VyseColors.onAccent,
        contentPadding: EdgeInsets.zero,
        dense: true,
        controlAffinity: ListTileControlAffinity.leading,
        title: Text(title, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700)),
        subtitle: Text(subtitle, style: TextStyle(fontSize: 12, color: VyseColors.textDim, height: 1.35)),
      );

  Widget _errorBanner() => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Text(
          _error!,
          style: const TextStyle(color: VyseColors.alert, fontSize: 12.5, height: 1.4),
        ),
      );

  Widget _footer() {
    final canImport = _plan != null && !_plan!.isEmpty && (_importLibrary || _importProgress) && !_busy;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: widget.asSheet ? 14 : 16, vertical: 12),
      child: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        runSpacing: 8,
        children: [
          if (_step != _BackupStep.hub)
            TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(() {
                        _step = _BackupStep.hub;
                        _error = null;
                      }),
              child: const Text('Back'),
            ),
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          if (_step == _BackupStep.fromUrl)
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: VyseColors.accent,
                foregroundColor: VyseColors.onAccent,
              ),
              onPressed: _busy ? null : _fetchFromUrl,
              child: const Text('Load Backup', style: TextStyle(fontWeight: FontWeight.w800)),
            )
          else if (_step == _BackupStep.preview && _plan != null && !_plan!.isEmpty)
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: VyseColors.accent,
                foregroundColor: VyseColors.onAccent,
              ),
              onPressed: canImport ? _applyImport : null,
              child: const Text('Import Backup', style: TextStyle(fontWeight: FontWeight.w800)),
            ),
        ],
      ),
    );
  }
}

class _ActionTile extends StatelessWidget {
  const _ActionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    this.accent = false,
    this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool accent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final disabled = onTap == null;
    return Pressable(
      onTap: onTap,
      focusRadius: 12,
      builder: (context, hovered, _) => AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          color: hovered
              ? VyseColors.surfaceHi
              : (accent ? VyseColors.accent.withValues(alpha: .08) : VyseColors.ink.withValues(alpha: .03)),
          border: Border.all(
            color: hovered
                ? VyseColors.strokeHi
                : (accent ? VyseColors.accent.withValues(alpha: .35) : VyseColors.stroke),
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                color: accent ? VyseColors.accent.withValues(alpha: .18) : VyseColors.ink.withValues(alpha: .06),
              ),
              child: Icon(
                icon,
                size: 20,
                color: disabled ? VyseColors.textFaint : (accent ? VyseColors.accent : VyseColors.text),
              ),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: disabled ? VyseColors.textFaint : VyseColors.text,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(fontSize: 12, color: VyseColors.textDim, height: 1.3),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              size: 20,
              color: disabled ? VyseColors.textFaint : VyseColors.textDim,
            ),
          ],
        ),
      ),
    );
  }
}

class _BrowserRow extends StatelessWidget {
  const _BrowserRow({
    required this.icon,
    required this.label,
    this.subtitle,
    this.highlight = false,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final String? subtitle;
  final bool highlight;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Pressable(
        onTap: onTap,
        focusRadius: 10,
        builder: (context, hovered, _) => AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            color: hovered ? VyseColors.surfaceHi : VyseColors.ink.withValues(alpha: .03),
            border: Border.all(color: hovered ? VyseColors.strokeHi : VyseColors.stroke),
          ),
          child: Row(
            children: [
              Icon(icon, size: 19, color: highlight ? VyseColors.accent : VyseColors.textDim),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: highlight ? FontWeight.w700 : FontWeight.w600,
                        color: VyseColors.text,
                      ),
                    ),
                    if (subtitle != null && subtitle!.isNotEmpty)
                      Text(
                        subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: VyseColors.textFaint),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
}

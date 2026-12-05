// Opening and saving Mihon / Tachiyomi backup files across desktops, phones, and TVs without
// third-party native file-picker plugins:
// - Windows: native Win32 Explorer Open/Save dialog (`comdlg32.dll` via `dart:ffi` on a worker isolate)
// - Android: Storage Access Framework (`ACTION_OPEN_DOCUMENT` / `ACTION_CREATE_DOCUMENT` via `vyse/files`)
// - macOS / Linux: native system file dialogs (`osascript` / `zenity` / `kdialog`), falling back cleanly
// - Everywhere (including TVs): built-in directory listing (`Downloads`, `Documents`, home) + URL download

import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../net.dart' show netClient;

class PickedBackupFile {
  const PickedBackupFile({
    required this.name,
    required this.bytes,
    this.path,
  });

  final String name;
  final Uint8List bytes;
  final String? path;
}

abstract final class BackupFileIo {
  static const _channel = MethodChannel('vyse/files');

  /// Test hooks for deterministic widget tests without opening OS dialogs.
  @visibleForTesting
  static Future<PickedBackupFile?> Function()? debugPick;

  @visibleForTesting
  static Future<String?> Function(String suggestedName, Uint8List bytes)? debugSave;

  /// Whether this device has a native OS file picker dialog (`Choose file…`).
  static bool get hasSystemPicker =>
      debugPick != null ||
      (!kIsWeb &&
          (Platform.isWindows ||
              Platform.isMacOS ||
              Platform.isLinux ||
              Platform.isAndroid ||
              Platform.isIOS));

  /// Opens the OS file picker for a Mihon / Tachiyomi backup (`.tachibk`, `.proto.gz`, `.json.gz`,
  /// `.json`). Returns `null` if cancelled or unsupported.
  static Future<PickedBackupFile?> pickSystemFile() async {
    if (debugPick != null) return debugPick!();
    if (kIsWeb) return null;

    if (Platform.isWindows) {
      final chosenPath = await Isolate.run(_win32OpenBackupDialog);
      if (chosenPath == null || chosenPath.isEmpty) return null;
      return readLocalPath(chosenPath);
    }

    if (Platform.isAndroid || Platform.isIOS) {
      try {
        final res = await _channel.invokeMapMethod<String, Object?>('pickFile');
        if (res == null) return null;
        final rawBytes = res['bytes'];
        if (rawBytes is! Uint8List) return null;
        final name = '${res['name'] ?? 'backup.tachibk'}';
        return PickedBackupFile(name: name, bytes: rawBytes);
      } on MissingPluginException {
        return null;
      }
    }

    if (Platform.isMacOS) {
      try {
        final res = await Process.run('osascript', [
          '-e',
          'POSIX path of (choose file with prompt "Select Mihon / Tachiyomi backup")',
        ]);
        if (res.exitCode != 0) return null;
        final chosen = '${res.stdout}'.trim();
        return chosen.isEmpty ? null : readLocalPath(chosen);
      } catch (_) {
        return null;
      }
    }

    if (Platform.isLinux) {
      for (final cmd in [
        ('zenity', ['--file-selection', '--title=Select Mihon / Tachiyomi backup']),
        ('kdialog', ['--getopenfilename', '.', '*.tachibk *.gz *.json *.proto']),
      ]) {
        try {
          final res = await Process.run(cmd.$1, cmd.$2);
          if (res.exitCode == 0) {
            final chosen = '${res.stdout}'.trim();
            if (chosen.isNotEmpty) return readLocalPath(chosen);
          }
          if (res.exitCode == 1) return null; // user cancelled
        } catch (_) {}
      }
    }

    return null;
  }

  /// Saves [bytes] as [suggestedName] via the OS Save dialog when available, else writes directly
  /// to the user's Downloads / Documents folder. Returns a human-readable saved location, or `null`
  /// if cancelled by the user.
  static Future<String?> saveBackupFile(String suggestedName, Uint8List bytes) async {
    if (debugSave != null) return debugSave!(suggestedName, bytes);
    if (kIsWeb) return null;

    if (Platform.isWindows) {
      final chosenPath = await Isolate.run(() => _win32SaveBackupDialog(suggestedName));
      if (chosenPath == null || chosenPath.isEmpty) return null;
      final file = File(chosenPath);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
      return file.path;
    }

    if (Platform.isAndroid || Platform.isIOS) {
      try {
        final savedName = await _channel.invokeMethod<String>('saveFile', {
          'name': suggestedName,
          'bytes': bytes,
        });
        if (savedName != null && savedName.isNotEmpty) return savedName;
        return null;
      } on MissingPluginException {
        // Fall through to Downloads / Documents on devices without a document picker (e.g. TVs)
      }
    }

    if (Platform.isMacOS) {
      try {
        final res = await Process.run('osascript', [
          '-e',
          'POSIX path of (choose file name with prompt "Save Mihon backup" default name "$suggestedName")',
        ]);
        if (res.exitCode != 0) return null;
        final chosen = '${res.stdout}'.trim();
        if (chosen.isEmpty) return null;
        final outPath = chosen.contains('.') ? chosen : '$chosen.tachibk';
        await File(outPath).writeAsBytes(bytes, flush: true);
        return outPath;
      } catch (_) {}
    }

    if (Platform.isLinux) {
      try {
        final res = await Process.run('zenity', [
          '--file-selection',
          '--save',
          '--confirm-overwrite',
          '--filename=$suggestedName',
        ]);
        if (res.exitCode == 0) {
          final chosen = '${res.stdout}'.trim();
          if (chosen.isNotEmpty) {
            await File(chosen).writeAsBytes(bytes, flush: true);
            return chosen;
          }
        } else if (res.exitCode == 1) {
          return null;
        }
      } catch (_) {}
    }

    // Fallback (TVs, iOS, or headless Linux): write directly into Downloads or Documents.
    final dir = await defaultBackupDirectory();
    await dir.create(recursive: true);
    final out = File(p.join(dir.path, suggestedName));
    await out.writeAsBytes(bytes, flush: true);
    return out.path;
  }

  /// Reads a backup file from a local path on disk.
  static Future<PickedBackupFile> readLocalPath(String rawPath) async {
    final cleaned = rawPath.trim().replaceAll(RegExp('^["\']+|["\']+\$'), '');
    final file = File(cleaned);
    if (!await file.exists()) {
      throw FileSystemException('Backup file not found', cleaned);
    }
    final bytes = await file.readAsBytes();
    return PickedBackupFile(name: p.basename(file.path), bytes: bytes, path: file.path);
  }

  /// Downloads a backup file from an HTTP/HTTPS URL (handy on TVs or cloud links).
  static Future<PickedBackupFile> fetchUrl(String rawUrl, {http.Client? client}) async {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
      throw const FormatException('Enter a valid http:// or https:// link.');
    }
    final res = await (client ?? netClient).get(uri).timeout(const Duration(seconds: 30));
    if (res.statusCode != 200) {
      throw HttpException('Server answered HTTP ${res.statusCode}.', uri: uri);
    }
    final seg = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : '';
    final name = seg.isNotEmpty ? seg : 'backup.tachibk';
    return PickedBackupFile(name: name, bytes: res.bodyBytes);
  }

  /// Default starting folder when browsing local files (`Downloads`, else `Documents`, else support).
  static Future<Directory> defaultBackupDirectory() async {
    try {
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
        if (home != null && home.isNotEmpty) {
          final dl = Directory(p.join(home, 'Downloads'));
          if (await dl.exists()) return dl;
        }
      }
      if (Platform.isAndroid) {
        final dl = Directory('/storage/emulated/0/Download');
        if (await dl.exists()) return dl;
      }
      final downloads = await getDownloadsDirectory();
      if (downloads != null && await downloads.exists()) return downloads;
    } catch (_) {}
    try {
      return await getApplicationDocumentsDirectory();
    } catch (_) {
      return Directory.current;
    }
  }

  /// Scans [dir] for subfolders and candidate backup files (`.tachibk`, `.gz`, `.proto`, `.json`).
  static Future<({List<Directory> folders, List<File> files})> listDirectory(Directory dir) async {
    final folders = <Directory>[];
    final files = <File>[];
    try {
      await for (final entity in dir.list(followLinks: false)) {
        final base = p.basename(entity.path);
        if (base.startsWith('.')) continue;
        if (entity is Directory) {
          folders.add(entity);
        } else if (entity is File && _looksLikeBackup(base)) {
          files.add(entity);
        }
      }
    } catch (_) {}
    folders.sort((a, b) => p.basename(a.path).toLowerCase().compareTo(p.basename(b.path).toLowerCase()));
    files.sort((a, b) => p.basename(a.path).toLowerCase().compareTo(p.basename(b.path).toLowerCase()));
    return (folders: folders, files: files);
  }

  static bool _looksLikeBackup(String fileName) {
    final low = fileName.toLowerCase();
    return low.endsWith('.tachibk') ||
        low.endsWith('.proto.gz') ||
        low.endsWith('.json.gz') ||
        low.endsWith('.gz') ||
        low.endsWith('.proto') ||
        low.endsWith('.json');
  }
}

// ───────── Win32 Common File Dialog (`comdlg32.dll`) ─────────

final class _OpenFileNameW extends ffi.Struct {
  @ffi.Uint32()
  external int lStructSize;

  @ffi.IntPtr()
  external int hwndOwner;

  @ffi.IntPtr()
  external int hInstance;

  external ffi.Pointer<ffi.Uint16> lpstrFilter;
  external ffi.Pointer<ffi.Uint16> lpstrCustomFilter;

  @ffi.Uint32()
  external int nMaxCustFilter;

  @ffi.Uint32()
  external int nFilterIndex;

  external ffi.Pointer<ffi.Uint16> lpstrFile;

  @ffi.Uint32()
  external int nMaxFile;

  external ffi.Pointer<ffi.Uint16> lpstrFileTitle;

  @ffi.Uint32()
  external int nMaxFileTitle;

  external ffi.Pointer<ffi.Uint16> lpstrInitialDir;
  external ffi.Pointer<ffi.Uint16> lpstrTitle;

  @ffi.Uint32()
  external int flags;

  @ffi.Uint16()
  external int nFileOffset;

  @ffi.Uint16()
  external int nFileExtension;

  external ffi.Pointer<ffi.Uint16> lpstrDefExt;

  @ffi.IntPtr()
  external int lCustData;

  @ffi.IntPtr()
  external int lpfnHook;

  external ffi.Pointer<ffi.Uint16> lpTemplateName;

  @ffi.IntPtr()
  external int pvReserved;

  @ffi.Uint32()
  external int dwReserved;

  @ffi.Uint32()
  external int flagsEx;
}

typedef _ComDlgNative = ffi.Int32 Function(ffi.Pointer<_OpenFileNameW>);
typedef _ComDlgDart = int Function(ffi.Pointer<_OpenFileNameW>);

ffi.Pointer<ffi.Uint16> _allocWideWithEmbeddedNulls(String s) {
  final units = s.codeUnits;
  final ptr = calloc<ffi.Uint16>(units.length + 1);
  for (var i = 0; i < units.length; i++) {
    ptr[i] = units[i];
  }
  ptr[units.length] = 0;
  return ptr;
}

String _readWideZeroTerminated(ffi.Pointer<ffi.Uint16> ptr, int maxChars) {
  final units = <int>[];
  for (var i = 0; i < maxChars; i++) {
    final c = ptr[i];
    if (c == 0) break;
    units.add(c);
  }
  return String.fromCharCodes(units);
}

String? _win32OpenBackupDialog() {
  const maxPath = 4096;
  const ofnExplorer = 0x00080000;
  const ofnFileMustExist = 0x00001000;
  const ofnPathMustExist = 0x00000800;
  const ofnNoChangeDir = 0x00000008;

  final comdlg = ffi.DynamicLibrary.open('comdlg32.dll');
  final getOpen = comdlg.lookupFunction<_ComDlgNative, _ComDlgDart>('GetOpenFileNameW');

  final ofn = calloc<_OpenFileNameW>();
  final fileBuf = calloc<ffi.Uint16>(maxPath);
  final filter = _allocWideWithEmbeddedNulls(
    'Mihon / Tachiyomi Backups (*.tachibk;*.gz;*.json)\x00*.tachibk;*.gz;*.json;*.proto\x00All Files (*.*)\x00*.*\x00\x00',
  );
  final title = _allocWideWithEmbeddedNulls('Select Mihon / Tachiyomi Backup');

  try {
    ofn.ref
      ..lStructSize = ffi.sizeOf<_OpenFileNameW>()
      ..lpstrFilter = filter
      ..nFilterIndex = 1
      ..lpstrFile = fileBuf
      ..nMaxFile = maxPath
      ..lpstrTitle = title
      ..flags = ofnExplorer | ofnFileMustExist | ofnPathMustExist | ofnNoChangeDir;

    final ok = getOpen(ofn);
    if (ok == 0) return null;
    final chosen = _readWideZeroTerminated(fileBuf, maxPath);
    return chosen.isEmpty ? null : chosen;
  } finally {
    calloc.free(title);
    calloc.free(filter);
    calloc.free(fileBuf);
    calloc.free(ofn);
  }
}

String? _win32SaveBackupDialog(String suggestedName) {
  const maxPath = 4096;
  const ofnExplorer = 0x00080000;
  const ofnOverwritePrompt = 0x00000002;
  const ofnPathMustExist = 0x00000800;
  const ofnNoChangeDir = 0x00000008;

  final comdlg = ffi.DynamicLibrary.open('comdlg32.dll');
  final getSave = comdlg.lookupFunction<_ComDlgNative, _ComDlgDart>('GetSaveFileNameW');

  final ofn = calloc<_OpenFileNameW>();
  final fileBuf = calloc<ffi.Uint16>(maxPath);
  final initialUnits = suggestedName.codeUnits;
  for (var i = 0; i < initialUnits.length && i < maxPath - 1; i++) {
    fileBuf[i] = initialUnits[i];
  }
  final filter = _allocWideWithEmbeddedNulls(
    'Mihon Backup (*.tachibk)\x00*.tachibk\x00All Files (*.*)\x00*.*\x00\x00',
  );
  final title = _allocWideWithEmbeddedNulls('Export Mihon Backup');
  final defExt = _allocWideWithEmbeddedNulls('tachibk');

  try {
    ofn.ref
      ..lStructSize = ffi.sizeOf<_OpenFileNameW>()
      ..lpstrFilter = filter
      ..nFilterIndex = 1
      ..lpstrFile = fileBuf
      ..nMaxFile = maxPath
      ..lpstrTitle = title
      ..lpstrDefExt = defExt
      ..flags = ofnExplorer | ofnOverwritePrompt | ofnPathMustExist | ofnNoChangeDir;

    final ok = getSave(ofn);
    if (ok == 0) return null;
    final chosen = _readWideZeroTerminated(fileBuf, maxPath);
    return chosen.isEmpty ? null : chosen;
  } finally {
    calloc.free(defExt);
    calloc.free(title);
    calloc.free(filter);
    calloc.free(fileBuf);
    calloc.free(ofn);
  }
}

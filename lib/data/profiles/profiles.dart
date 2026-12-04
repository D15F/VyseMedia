// Profiles (2026-12-04, the user: "netflix style who's watching? and you can make up to 5
// profiles ... each profile has its own continue watching, settings, trakt sync, simkl ect ect,
// its own data").
//
// A profile's data is everything VyseTV keeps in its saved settings (Continue watching, My List,
// History, the settings themselves, the VyseTV account it is signed in with), its Trakt, Simkl
// and AniList sign-ins, and the tracker updates still waiting to go out. Only one profile's data
// is in place at a time; the others' wait in files of their own (profiles/<id>.json).
//
// Changing profile happens as VyseTV starts, before anything reads its data ([prepare], first
// thing in main): picking another profile marks it as next and starts the app again ([switchTo]).
//
// Shared by every profile, as things of the device: Downloads, this device's own settings
// (device.*), debrid, Usenet, FebBox and media server sign-ins, and the update checks.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../trackers/token_store.dart';
import '../trackers/tracker.dart';

class Profile {
  const Profile({required this.id, required this.name, this.color = 0});
  final String id;
  final String name;

  /// Which of [Profiles.colors] its picture is.
  final int color;

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'color': color};
  static Profile? fromJson(Object? j) {
    if (j is! Map || j['id'] is! String) return null;
    return Profile(id: j['id'] as String, name: '${j['name'] ?? 'Profile'}', color: (j['color'] as num?)?.toInt() ?? 0);
  }

  Profile copyWith({String? name, int? color}) => Profile(id: id, name: name ?? this.name, color: color ?? this.color);
}

abstract final class Profiles {
  static const most = 5;

  /// The colours a profile's picture can be.
  static const colors = [0xFF4F7CFF, 0xFFE5484D, 0xFF2EB67D, 0xFFF5A524, 0xFFA855F7, 0xFF14B8C4, 0xFFEC4899, 0xFF8B9BB4];

  // (kept apart from every profile's data: never swapped)
  static const _listKey = 'vyse.profiles.list';
  static const _activeKey = 'vyse.profiles.active';
  static const _nextKey = 'vyse.profiles.next';
  static const _askKey = 'vyse.profiles.ask';
  static const _pickedKey = 'vyse.profiles.picked';

  /// Every profile, in order. Empty until a second one is made: until then there is only "you".
  static final list = ValueNotifier<List<Profile>>(const []);

  /// The profile whose data is in place.
  static final active = ValueNotifier<String?>(null);

  /// Ask "Who's watching?" each time VyseTV opens (with two profiles or more).
  static final ask = ValueNotifier<bool>(true);

  /// This start came from picking a profile (switchTo): don't ask again.
  static bool _justPicked = false;

  static Profile? get current => list.value.where((p) => p.id == active.value).firstOrNull;

  /// Whether "Who's watching?" opens as the app starts.
  static bool get askNow => list.value.length > 1 && ask.value && !_justPicked;

  static bool _shared(String key) => key.startsWith('vyse.profiles.') || key.startsWith('device.');

  /// First thing as VyseTV starts: reads the profiles, and puts the next one's data in place
  /// when one was picked.
  static Future<void> prepare() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _read(prefs);
      final next = prefs.getString(_nextKey);
      _justPicked = prefs.getBool(_pickedKey) ?? false;
      if (_justPicked) await prefs.remove(_pickedKey);
      if (next == null) return;
      await prefs.remove(_nextKey);
      if (next == active.value || !list.value.any((p) => p.id == next)) return;
      await _swap(prefs, from: active.value!, to: next);
      active.value = next;
      await prefs.setString(_activeKey, next);
    } catch (e) {
      debugPrint('Profiles: $e');
    }
  }

  static void _read(SharedPreferences prefs) {
    try {
      final raw = prefs.getString(_listKey);
      final l = raw == null ? const [] : (json.decode(raw) as List);
      list.value = [for (final j in l) ?Profile.fromJson(j)];
    } catch (_) {
      list.value = const [];
    }
    active.value = prefs.getString(_activeKey) ?? list.value.firstOrNull?.id;
    ask.value = prefs.getBool(_askKey) ?? true;
  }

  static Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_listKey, json.encode([for (final p in list.value) p.toJson()]));
    if (active.value != null) await prefs.setString(_activeKey, active.value!);
    await prefs.setBool(_askKey, ask.value);
  }

  static Future<void> setAsk(bool on) async {
    ask.value = on;
    await _save();
  }

  static int _made = 0;
  static String _newId() {
    String id;
    do {
      id = 'p${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}${(_made++).toRadixString(36)}';
    } while (list.value.any((p) => p.id == id));
    return id;
  }

  /// A new profile named [name]. With [copySettings], it starts with the settings and addons of
  /// the profile in use (none of its history, lists or sign-ins). The first one made also makes
  /// a profile of what is here now, named [youName].
  static Future<Profile?> add(String name, {int color = 1, bool copySettings = true, Set<String> settingKeys = const {}, String youName = 'You'}) async {
    if (list.value.length >= most) return null;
    final prefs = await SharedPreferences.getInstance();
    var l = [...list.value];
    if (l.isEmpty) {
      final me = Profile(id: _newId(), name: youName, color: 0);
      l = [me];
      active.value = me.id;
    }
    final p = Profile(id: _newId(), name: name.trim().isEmpty ? 'Profile ${l.length + 1}' : name.trim(), color: color);
    // its data to start with
    final prefsOut = <String, Object?>{};
    if (copySettings) {
      for (final k in prefs.getKeys()) {
        if (_shared(k) || !settingKeys.contains(k)) continue;
        prefsOut[k] = _value(prefs.get(k));
      }
    }
    await _write(p.id, {'prefs': prefsOut, 'tokens': const {}, 'outbox': null});
    list.value = [...l, p];
    await _save();
    return p;
  }

  static Future<void> rename(String id, {String? name, int? color}) async {
    list.value = [for (final p in list.value) p.id == id ? p.copyWith(name: name, color: color) : p];
    await _save();
  }

  /// Removes profile [id] and everything it kept (not the one in use).
  static Future<bool> remove(String id) async {
    if (id == active.value) return false;
    list.value = [for (final p in list.value) if (p.id != id) p];
    try {
      final f = await _file(id);
      if (await f.exists()) await f.delete();
    } catch (_) {}
    // one left: no more asking, it's simply VyseTV again
    if (list.value.length == 1) list.value = const [];
    await _save();
    return true;
  }

  /// Watch as [id]: its data is put in place as VyseTV starts again. False where the app can't
  /// start itself again: it closes, and the profile is in place when it's opened.
  static Future<bool> switchTo(String id) async {
    if (id == active.value) return true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_nextKey, id);
    await prefs.setBool(_pickedKey, true);
    return restart();
  }

  // ── restarting ──

  static const _device = MethodChannel('vyse/device');

  /// Starts VyseTV again: a new copy on a computer, the activity again on Android. Elsewhere
  /// (iPhone, Apple TV, LG, Samsung) false: the caller says to open it again, then [quit].
  static Future<bool> restart() async {
    final r = debugRestart;
    if (r != null) return r();
    if (kIsWeb) return false;
    try {
      if (Platform.isAndroid) {
        final ok = await _device.invokeMethod<bool>('restartApp');
        return ok ?? false;
      }
      if (Platform.isWindows) {
        // (a moment's wait, so this copy has let go of its files first)
        final exe = Platform.resolvedExecutable.replaceAll("'", "''");
        await Process.start(
          'powershell',
          ['-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-Command', "Start-Sleep -Milliseconds 900; Start-Process -FilePath '$exe'"],
          mode: ProcessStartMode.detached,
        );
        exit(0);
      }
      if (Platform.isLinux && Platform.environment['APPIMAGE'] != null) {
        await Process.start('/bin/sh', ['-c', 'sleep 1; "\$APPIMAGE" &'], mode: ProcessStartMode.detached);
        exit(0);
      }
      if (Platform.isLinux || Platform.isMacOS) {
        final exe = Platform.resolvedExecutable;
        final app = Platform.isMacOS && exe.contains('.app/') ? exe.substring(0, exe.indexOf('.app/') + 4) : null;
        final cmd = app != null ? 'sleep 1; open -n "$app"' : 'sleep 1; "$exe" &';
        await Process.start('/bin/sh', ['-c', cmd], mode: ProcessStartMode.detached);
        exit(0);
      }
    } catch (e) {
      debugPrint('Profiles: restart: $e');
    }
    return false;
  }

  /// Tests: what restarting and closing do instead, and where the profiles' files go.
  @visibleForTesting
  static Future<bool> Function()? debugRestart;
  @visibleForTesting
  static VoidCallback? debugQuit;
  @visibleForTesting
  static Directory? debugDir;

  /// Closes VyseTV (where it can't start itself again).
  static void quit() {
    final q = debugQuit;
    if (q != null) return q();
    if (Platform.isAndroid || Platform.isIOS) {
      SystemNavigator.pop();
      Timer(const Duration(milliseconds: 400), () => exit(0));
    } else {
      exit(0);
    }
  }

  // ── a profile's data ──

  static Future<Directory> _support() async => debugDir ?? await getApplicationSupportDirectory();

  static Future<File> _file(String id) async {
    final dir = Directory('${(await _support()).path}${Platform.pathSeparator}profiles');
    await dir.create(recursive: true);
    return File('${dir.path}${Platform.pathSeparator}$id.json');
  }

  static Future<void> _write(String id, Map<String, Object?> data) async {
    final f = await _file(id);
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(json.encode(data), flush: true);
    if (await f.exists()) await f.delete();
    await tmp.rename(f.path);
  }

  static Object? _value(Object? v) => v is List ? [for (final x in v) '$x'] : v;

  static Future<File> _outbox() async => File('${(await _support()).path}${Platform.pathSeparator}tracker_outbox.json');

  /// Sets [from]'s data aside and puts [to]'s in its place.
  static Future<void> _swap(SharedPreferences prefs, {required String from, required String to}) async {
    // what's here now, kept as [from]'s
    final mine = <String, Object?>{};
    for (final k in prefs.getKeys()) {
      if (!_shared(k)) mine[k] = _value(prefs.get(k));
    }
    final tokens = <String, Object?>{};
    for (final id in TrackerId.values) {
      final t = await TokenStore.read(id);
      if (t != null) tokens[id.name] = t.toJson();
    }
    final outbox = await _outbox();
    final pending = await outbox.exists() ? await outbox.readAsString() : null;
    await _write(from, {'prefs': mine, 'tokens': tokens, 'outbox': pending});

    // [to]'s, in place
    final f = await _file(to);
    final Map<String, dynamic> theirs = await f.exists() ? (json.decode(await f.readAsString()) as Map<String, dynamic>) : const {};
    for (final k in mine.keys) {
      await prefs.remove(k);
    }
    final p = (theirs['prefs'] as Map?) ?? const {};
    for (final e in p.entries) {
      final k = '${e.key}', v = e.value;
      if (_shared(k)) continue;
      if (v is bool) {
        await prefs.setBool(k, v);
      } else if (v is int) {
        await prefs.setInt(k, v);
      } else if (v is double) {
        await prefs.setDouble(k, v);
      } else if (v is String) {
        await prefs.setString(k, v);
      } else if (v is List) {
        await prefs.setStringList(k, [for (final x in v) '$x']);
      }
    }
    final t = (theirs['tokens'] as Map?) ?? const {};
    for (final id in TrackerId.values) {
      final j = t[id.name];
      if (j is Map) {
        await TokenStore.write(id, TrackerToken.fromJson(Map<String, dynamic>.from(j)));
      } else {
        await TokenStore.delete(id);
      }
    }
    final o = theirs['outbox'];
    if (o is String) {
      await outbox.writeAsString(o, flush: true);
    } else if (await outbox.exists()) {
      await outbox.delete();
    }
  }
}

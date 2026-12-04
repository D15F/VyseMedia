// Profiles (lib/data/profiles/profiles.dart): each profile's data is set aside and put back as
// VyseTV starts; this device's own settings stay with the device.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vyse_tv/data/profiles/profiles.dart';

void main() {
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vyse_profiles');
    Profiles.debugDir = dir;
    Profiles.debugRestart = () async => true;
  });
  tearDown(() async {
    Profiles.debugDir = null;
    Profiles.debugRestart = null;
    await dir.delete(recursive: true);
  });

  test("a second profile starts with the settings in use and none of the history; switching swaps each one's data", () async {
    SharedPreferences.setMockInitialValues({
      'play.quality': 'best',
      'look.theme': 'ocean',
      'progress.entries': '[{"id":1}]',
      'mylist.items': '[42]',
      'device.brightness': 120,
    });
    await Profiles.prepare();
    expect(Profiles.list.value, isEmpty, reason: 'no profiles until a second one is made');
    expect(Profiles.askNow, isFalse);

    final kid = await Profiles.add('Kid', color: 2, settingKeys: {'play.quality', 'look.theme'}, youName: 'Ayman');
    expect(kid, isNotNull);
    expect([for (final p in Profiles.list.value) p.name], ['Ayman', 'Kid'], reason: "what's here became the first profile");
    final me = Profiles.list.value.first.id;
    expect(Profiles.active.value, me);

    // Kid picked: VyseTV starts again, and Kid's data is put in place first thing
    expect(await Profiles.switchTo(kid!.id), isTrue);
    await Profiles.prepare();
    final prefs = await SharedPreferences.getInstance();
    expect(Profiles.active.value, kid.id);
    expect(prefs.getString('play.quality'), 'best', reason: 'settings copied');
    expect(prefs.getString('look.theme'), 'ocean');
    expect(prefs.getString('progress.entries'), isNull, reason: 'none of the history');
    expect(prefs.getString('mylist.items'), isNull);
    expect(prefs.getInt('device.brightness'), 120, reason: "the device's own settings stay");
    expect(Profiles.askNow, isFalse, reason: "a start from picking doesn't ask again");

    // Kid changes things; back to the first profile
    await prefs.setString('look.theme', 'rose');
    await prefs.setString('progress.entries', '[{"id":7}]');
    await Profiles.switchTo(me);
    await Profiles.prepare();
    expect(Profiles.active.value, me);
    expect(prefs.getString('look.theme'), 'ocean');
    expect(prefs.getString('progress.entries'), '[{"id":1}]');
    expect(prefs.getString('mylist.items'), '[42]');

    // and Kid's is where it was left
    final saved = json.decode(await File('${dir.path}${Platform.pathSeparator}profiles${Platform.pathSeparator}${kid.id}.json').readAsString()) as Map;
    expect((saved['prefs'] as Map)['look.theme'], 'rose');
    expect((saved['prefs'] as Map)['progress.entries'], '[{"id":7}]');

    // the next start asks who's watching
    await Profiles.prepare();
    expect(Profiles.askNow, isTrue);
  });

  test('five at most; the one in use stays; removing all but one leaves plain VyseTV', () async {
    SharedPreferences.setMockInitialValues({});
    await Profiles.prepare();
    for (var i = 0; i < 4; i++) {
      expect(await Profiles.add('P$i', copySettings: false), isNotNull);
    }
    expect(Profiles.list.value.length, Profiles.most);
    expect(await Profiles.add('Too many'), isNull);
    expect(await Profiles.remove(Profiles.active.value!), isFalse, reason: "the profile in use can't be removed");
    for (final p in [...Profiles.list.value]) {
      if (p.id != Profiles.active.value) await Profiles.remove(p.id);
    }
    expect([for (final p in Profiles.list.value) '${p.name}${p.id == Profiles.active.value ? '*' : ''}'], isEmpty);
  });
}

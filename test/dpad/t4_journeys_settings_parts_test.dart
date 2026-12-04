// Settings > Playback and Appearance as parts you open one at a time (the user, 2026-12-04: "the
// playback and apperance settings would be too much, too cluttered, so organize them into
// sections i can enter"), and Who's watching? (profiles), with a remote.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vyse_tv/core/platform/platform_detector.dart';
import 'package:vyse_tv/data/app_settings.dart';
import 'package:vyse_tv/data/profiles/profiles.dart';
import 'package:vyse_tv/screens/profile/profile_page.dart';
import 'package:vyse_tv/screens/profiles/profiles_page.dart';
import 'package:vyse_tv/widgets/common.dart';

import 'bed/phase8_pages.dart' show openSettings;
import 'harness.dart';

String _tip() => FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<Pressable>()?.tooltip ?? '';

void main() {
  setUpAll(() async {
    await Bed.boot(as: TargetPlatform.android);
    await TvDetectionService.getInstance(forceTv: true);
  });
  final tv = OnScreens([Screens.tv]);

  testWidgets('Playback: Right into its parts, OK opens one onto its first setting, Up is its Back link, Back closes it onto its row', (t) async {
    await openSettings(t, 'Playback');
    await Bed.dpadMode(t);
    expect(find.text('Quality and sound'), findsOneWidget, reason: 'the tab is a list of parts');
    expect(find.text('Preferred quality'), findsNothing, reason: 'their settings wait inside them');
    await Bed.right(t);
    for (var i = 0; i < 8 && !Bed.focused().contains("'Player'"); i++) {
      await Bed.up(t);
    }
    expect(Bed.focused(), contains("'Player'"), reason: 'Up goes to the first part: ${Bed.focused()}');
    await Bed.down(t);
    expect(Bed.focused(), contains('Quality and sound'), reason: 'Down goes along the parts');
    await Bed.ok(t);
    await Bed.settle(t, rounds: 3);
    expect(find.text('Preferred quality'), findsOneWidget, reason: 'OK opens the part');
    expect(Bed.focused(), contains('_Dropdown'), reason: 'onto its first setting');
    expect(Bed.focusInView(), isTrue);
    await Bed.picture(t, 'settings_parts/quality_tv');
    await Bed.up(t);
    expect(Bed.focused(), contains('Back to Playback'), reason: 'Up from it is the Back link');
    await Bed.down(t);
    expect(Bed.focused(), contains('_Dropdown'), reason: 'and Down goes back into its settings');
    await Bed.back(t);
    await Bed.settle(t, rounds: 2);
    expect(find.text('Preferred quality'), findsNothing, reason: 'Back closes the part');
    expect(Bed.focused(), contains('Quality and sound'), reason: 'and the ring is back on its row');
    expect(find.byType(ProfilePage), findsOneWidget, reason: 'still in Settings');
  }, variant: tv);

  testWidgets('Appearance: the content warning switch is in Player, and OK flips it', (t) async {
    await openSettings(t, 'Appearance', part: 'Player');
    await Bed.dpadMode(t);
    final was = AppSettings.contentWarning.value;
    await Bed.focus(t, find.descendant(of: find.ancestor(of: find.text('Content warning'), matching: find.byType(Row)).first, matching: find.byType(Pressable)).first);
    await Bed.ok(t);
    expect(AppSettings.contentWarning.value, !was);
    await Bed.ok(t);
    expect(AppSettings.contentWarning.value, was);
  }, variant: tv);

  group("Who's watching?", () {
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('vyse_profiles');
      Profiles.debugDir = dir;
      Profiles.debugRestart = () async => true;
      Profiles.list.value = const [];
      Profiles.active.value = null;
    });
    tearDown(() async {
      Profiles.debugDir = null;
      Profiles.debugRestart = null;
      Profiles.list.value = const [];
      Profiles.active.value = null;
      await dir.delete(recursive: true);
    });

    testWidgets('the ring starts on you, Right reaches Add profile, a profile is made, and OK on it asks VyseTV to start again as it', (t) async {
      await Bed.pumpShell(t);
      await Bed.dpadMode(t);
      await Bed.push(t, const WhoIsWatchingPage());
      await Bed.settle(t, rounds: 2);
      expect(find.text("Who's watching?"), findsOneWidget);
      expect(_tip(), isNot('Add profile'), reason: 'the ring starts on the profile in use');
      await Bed.right(t);
      expect(_tip(), 'Add profile');
      await Bed.ok(t);
      await Bed.settle(t, rounds: 2);
      expect(find.text('Add a profile'), findsOneWidget, reason: 'OK opens the box');
      await t.enterText(find.byType(TextField), 'Kid');
      await Bed.settle(t, rounds: 1);
      await Bed.focus(t, find.widgetWithText(Pressable, 'Add').last);
      await Bed.ok(t);
      for (var i = 0; i < 20 && Profiles.list.value.length < 2; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await Bed.settle(t, rounds: 1);
      }
      expect([for (final p in Profiles.list.value) p.name].last, 'Kid', reason: 'the profile is made');
      expect(find.text('Kid'), findsOneWidget);
      await Bed.picture(t, 'settings_parts/whos_watching_tv');
      // over to Kid, and OK: VyseTV is asked to start again as Kid
      for (var i = 0; i < 4 && _tip() != 'Kid'; i++) {
        await Bed.right(t);
      }
      expect(_tip(), 'Kid', reason: 'Right goes along the profiles');
      await Bed.ok(t);
      for (var i = 0; i < 10; i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await Bed.settle(t, rounds: 1);
      }
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('vyse.profiles.next'), Profiles.list.value.last.id, reason: 'Kid is next, as VyseTV starts again');
      await Bed.back(t);
    }, variant: tv);
  });
}

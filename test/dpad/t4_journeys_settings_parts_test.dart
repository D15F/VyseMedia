// Settings > Playback and Appearance as parts you open one at a time (the user, 2026-12-04: "the
// playback and apperance settings would be too much, too cluttered, so organize them into
// sections i can enter"), with a remote. (Who's watching? is in t4_journeys_profiles_test.dart.)

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vyse_tv/core/platform/platform_detector.dart';
import 'package:vyse_tv/data/app_settings.dart';
import 'package:vyse_tv/screens/profile/profile_page.dart';
import 'package:vyse_tv/widgets/common.dart';

import 'bed/phase8_pages.dart' show openSettings;
import 'harness.dart';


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
}

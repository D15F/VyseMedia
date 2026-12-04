// VyseTV addition (not in upstream).
//
// Game controllers: an Xbox, PlayStation or Switch Pro controller, or a plain USB or Bluetooth
// one, drives the app as a remote does. Its buttons become keys the D-pad kit and the players
// already answer, so no page needs to know a controller from a remote or a keyboard:
//
//   D-pad, left stick        the arrows
//   A (PlayStation: Cross)   OK (gameButtonA)
//   B (Circle)               Back (gameButtonB)
//   X (Square)               the menu a held OK opens (gameButtonX)
//   Y (Triangle), Start      play/pause
//   View, Share, Minus       the Menu key (contextMenu): that same menu
//   LB, RB                   previous and next (the player's next episode)
//   LT, RT                   rewind and fast forward (the player's seek)
//
// Each platform's runner reads the controllers, and only while Settings has them on (it is told
// with `enable`):
//   Windows   windows/runner/gamepads.cpp: XInput (Xbox controllers and the many that speak it),
//             and the older joystick API for PlayStation, Switch Pro and plain USB ones
//   macOS     macos/Runner/MainFlutterWindow.swift and iOS ios/Runner/AppDelegate.swift: Apple's
//             GameController
//   Linux     linux/runner/gamepads.cc: the kernel's joystick devices (/dev/input/js*)
//   Android   MainActivity.kt: the sticks, the triggers, and a D-pad that comes as a hat. Android
//             sends a controller's buttons as keys by itself; A, B and X are keys the kit knows,
//             and the rest (Y, Start, Select, the shoulders, triggers that are buttons too) are
//             turned into the keys above here, as they come ([nativeKey]).
// What a runner sends: `button` {name, down}, `stick` {x, y} (each -1 to 1, up is +y),
// `connected` (a controller's name, or null when there is none) and `reset` (let go of
// everything: the window went behind another, or a controller went).
//
// The keys go in the way a keyboard's do, into HardwareKeyboard and then down the focus, so all
// that watches keys sees them: the app goes into D-pad mode, the ring shows, a held arrow
// repeats and speeds up (DpadRoot), a held A opens a card's menu. Nothing is left held down:
// what is held goes up when the app goes to the background, a controller goes, or Settings
// turns controllers off.
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../data/app_settings.dart';

/// A controller's buttons, by the names the runners send. The directions are its D-pad's (the
/// left stick's come through [GamepadStick]); a, b, x and y are where an Xbox controller has
/// them: a at the bottom, b on the right, x on the left, y on top.
enum GamepadButton {
  up,
  down,
  left,
  right,
  a,
  b,
  x,
  y,
  lb,
  rb,
  lt,
  rt,
  start,
  select;

  bool get isDirection => index <= GamepadButton.right.index;

  GamepadButton? get opposite => switch (this) {
    GamepadButton.up => GamepadButton.down,
    GamepadButton.down => GamepadButton.up,
    GamepadButton.left => GamepadButton.right,
    GamepadButton.right => GamepadButton.left,
    _ => null,
  };

  /// While held, how often it presses again (after [Gamepad.repeatAfter]), as a held key does;
  /// null for a button that presses once however long it is held. The arrows as fast as DpadRoot
  /// ever steps; the triggers ten skips a second.
  Duration? get repeatEvery => isDirection
      ? const Duration(milliseconds: 40)
      : (this == GamepadButton.lt || this == GamepadButton.rt ? const Duration(milliseconds: 100) : null);

  /// The key this button is.
  LogicalKeyboardKey get key => switch (this) {
    GamepadButton.up => LogicalKeyboardKey.arrowUp,
    GamepadButton.down => LogicalKeyboardKey.arrowDown,
    GamepadButton.left => LogicalKeyboardKey.arrowLeft,
    GamepadButton.right => LogicalKeyboardKey.arrowRight,
    GamepadButton.a => LogicalKeyboardKey.gameButtonA,
    GamepadButton.b => LogicalKeyboardKey.gameButtonB,
    GamepadButton.x => LogicalKeyboardKey.gameButtonX,
    GamepadButton.y || GamepadButton.start => LogicalKeyboardKey.mediaPlayPause,
    GamepadButton.select => LogicalKeyboardKey.contextMenu,
    GamepadButton.lb => LogicalKeyboardKey.mediaTrackPrevious,
    GamepadButton.rb => LogicalKeyboardKey.mediaTrackNext,
    GamepadButton.lt => LogicalKeyboardKey.mediaRewind,
    GamepadButton.rt => LogicalKeyboardKey.mediaFastForward,
  };

  /// The same key as a place on a keyboard (HardwareKeyboard keeps what is held by it).
  PhysicalKeyboardKey get physicalKey => switch (this) {
    GamepadButton.up => PhysicalKeyboardKey.arrowUp,
    GamepadButton.down => PhysicalKeyboardKey.arrowDown,
    GamepadButton.left => PhysicalKeyboardKey.arrowLeft,
    GamepadButton.right => PhysicalKeyboardKey.arrowRight,
    GamepadButton.a => PhysicalKeyboardKey.gameButtonA,
    GamepadButton.b => PhysicalKeyboardKey.gameButtonB,
    GamepadButton.x => PhysicalKeyboardKey.gameButtonX,
    GamepadButton.y || GamepadButton.start => PhysicalKeyboardKey.mediaPlayPause,
    GamepadButton.select => PhysicalKeyboardKey.contextMenu,
    GamepadButton.lb => PhysicalKeyboardKey.mediaTrackPrevious,
    GamepadButton.rb => PhysicalKeyboardKey.mediaTrackNext,
    GamepadButton.lt => PhysicalKeyboardKey.mediaRewind,
    GamepadButton.rt => PhysicalKeyboardKey.mediaFastForward,
  };
}

/// The left stick as the arrows: which one it holds down.
///
/// A direction goes down only well out of the middle ([pressAt]) and comes up only once the
/// stick is well back ([releaseAt]), so a stick resting near the edge cannot flicker a key up and
/// down. And the axis a push set off along is kept until the other clearly takes over
/// ([takeOver]), so a push that drifts across the diagonal does not jump between two arrows.
class GamepadStick {
  GamepadStick({this.pressAt = .55, this.releaseAt = .35, this.takeOver = 1.5});

  /// How far out (0 to 1) the stick goes for its direction to go down.
  final double pressAt;

  /// How far back it comes for that direction to come up.
  final double releaseAt;

  /// How many times further out along the other axis the stick must be for that one to take
  /// over (and then also past [pressAt]).
  final double takeOver;

  GamepadButton? _held;

  /// The direction held down now, if any.
  GamepadButton? get held => _held;

  /// The stick is at [x] (right is 1) and [y] (up is 1): the direction that came up and the one
  /// that went down, each null when none did.
  (GamepadButton?, GamepadButton?) move(double x, double y) {
    final held = _held;
    if (held != null) {
      final sideways = held == GamepadButton.left || held == GamepadButton.right;
      final sign = held == GamepadButton.right || held == GamepadButton.up ? 1.0 : -1.0;
      final along = (sideways ? x : y) * sign;
      final across = (sideways ? y : x).abs();
      final overtaken = across >= pressAt && across > along * takeOver;
      if (along >= releaseAt && !overtaken) return (null, null);
    }
    final ax = x.abs(), ay = y.abs();
    GamepadButton? now;
    if ((ax > ay ? ax : ay) >= pressAt) {
      now = ax >= ay ? (x > 0 ? GamepadButton.right : GamepadButton.left) : (y > 0 ? GamepadButton.up : GamepadButton.down);
    }
    if (now == held) return (null, null);
    _held = now;
    return (held, now);
  }

  /// Back to the middle without a word: the held direction, which the caller lets go of itself.
  GamepadButton? reset() {
    final was = _held;
    _held = null;
    return was;
  }
}

enum _Edge { down, repeat, up }

/// The controllers, turned into keys (see the top of this file). One for the app: [instance],
/// started once from main().
class Gamepad with WidgetsBindingObserver {
  Gamepad({@visibleForTesting void Function(KeyEvent event)? send}) : _send = send ?? _intoTheApp;

  static final instance = Gamepad();

  static const channel = MethodChannel('vyse/gamepad');

  /// A held button's first repeat comes this long after it went down, as a keyboard's does.
  static const repeatAfter = Duration(milliseconds: 400);

  /// The name of a connected controller (the first, with several), or null: for Settings.
  final connected = ValueNotifier<String?>(null);

  final void Function(KeyEvent event) _send;
  final _stick = GamepadStick();

  // What holds each button down: 'pad' (the runner's button), 'stick', or 'key' (a key Android
  // sent for it). The key goes up when the last of them lets go, so a D-pad and the stick
  // pushed the same way, or a trigger Android sends both as a key and as motion, are one press.
  final _holds = <GamepadButton, Set<String>>{};
  final _repeats = <GamepadButton, Timer>{};
  bool _started = false;

  /// Buttons held down now (their keys are down in the app).
  @visibleForTesting
  Set<GamepadButton> get held => _holds.keys.toSet();

  void start() {
    if (_started) return;
    _started = true;
    channel.setMethodCallHandler((call) async => handle(call.method, call.arguments));
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(nativeKey);
    AppSettings.gamepad.addListener(_settingChanged);
    _settingChanged();
  }

  void _settingChanged() {
    final on = AppSettings.gamepad.value;
    if (!on) {
      connected.value = null;
      // (after the key being handled now, when it was a key that turned this off)
      scheduleMicrotask(letGoOfAll);
    }
    // (a platform with nothing reading controllers says so: nothing to do there)
    unawaited(channel.invokeMethod<void>('enable', on).catchError((Object _) {}));
  }

  /// One message from a runner. Public for the tests.
  @visibleForTesting
  void handle(String method, Object? args) {
    switch (method) {
      case 'button':
        if (args is! Map) return;
        final button = GamepadButton.values.asNameMap()[args['name']];
        if (button != null) press(button, down: args['down'] == true);
      case 'stick':
        if (args is! Map) return;
        final x = args['x'], y = args['y'];
        if (x is num && y is num) moveStick(x.toDouble(), y.toDouble());
      case 'connected':
        final name = args is String && args.trim().isNotEmpty ? args.trim() : null;
        connected.value = AppSettings.gamepad.value ? name : null;
        if (name == null) letGoOfAll();
      case 'reset':
        letGoOfAll();
    }
  }

  /// [button] went down or came up. [by] is what moved it (see [_holds]).
  void press(GamepadButton button, {required bool down, String by = 'pad'}) {
    if (!down) {
      final holds = _holds[button];
      if (holds == null || !holds.remove(by) || holds.isNotEmpty) return;
      _up(button);
      return;
    }
    if (!AppSettings.gamepad.value) return;
    // never two opposite arrows at once: the one held goes up first
    final opposite = button.opposite;
    if (opposite != null && _holds.containsKey(opposite)) _up(opposite);
    final holds = _holds.putIfAbsent(button, () => <String>{});
    final first = holds.isEmpty;
    holds.add(by);
    if (!first) return;
    _key(button, _Edge.down);
    final every = button.repeatEvery;
    if (every == null) return;
    _repeats[button] = Timer(repeatAfter, () {
      _key(button, _Edge.repeat);
      _repeats[button] = Timer.periodic(every, (_) => _key(button, _Edge.repeat));
    });
  }

  /// The left stick is at [x], [y] (each -1 to 1, up is +y).
  void moveStick(double x, double y) {
    if (!AppSettings.gamepad.value) return;
    final (cameUp, wentDown) = _stick.move(x, y);
    if (cameUp != null) press(cameUp, down: false, by: 'stick');
    if (wentDown != null) press(wentDown, down: true, by: 'stick');
  }

  /// Everything held goes up, the stick back to the middle.
  void letGoOfAll() {
    _stick.reset();
    for (final button in _holds.keys.toList()) {
      _up(button);
    }
  }

  void _up(GamepadButton button) {
    _holds.remove(button);
    _repeats.remove(button)?.cancel();
    _key(button, _Edge.up);
  }

  void _key(GamepadButton button, _Edge edge) {
    final physical = button.physicalKey, logical = button.key;
    final at = Duration(milliseconds: DateTime.now().millisecondsSinceEpoch);
    const pad = ui.KeyEventDeviceType.gamepad;
    _send(switch (edge) {
      _Edge.down => KeyDownEvent(physicalKey: physical, logicalKey: logical, timeStamp: at, deviceType: pad),
      _Edge.repeat => KeyRepeatEvent(physicalKey: physical, logicalKey: logical, timeStamp: at, deviceType: pad),
      _Edge.up => KeyUpEvent(physicalKey: physical, logicalKey: logical, timeStamp: at, deviceType: pad),
    });
  }

  /// A key into the app the way the engine puts one in: HardwareKeyboard (which keeps what is
  /// held, and whose watchers switch the app to D-pad mode), then the focus (FocusManager's
  /// handlers, DpadRoot's among them, then the focused control and up through its parents).
  static void _intoTheApp(KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    final isDown = keyboard.physicalKeysPressed.contains(event.physicalKey);
    // A key goes down once, and repeats and comes up only while down: the same key held on a
    // keyboard meanwhile leaves the controller's press out rather than break that.
    if (event is KeyDownEvent ? isDown : !isDown) return;
    keyboard.handleKeyEvent(event);
    // (Flutter has no other way in to the focus for a key that did not come from the engine;
    // KeyMessage and this handler are what the engine's own keys still go through)
    // ignore: deprecated_member_use
    ServicesBinding.instance.keyEventManager.keyMessageHandler?.call(KeyMessage(<KeyEvent>[event], null));
  }

  // Android's own keys for a controller's buttons that the app has no use for as they are.
  static final _nativeButtons = <LogicalKeyboardKey, GamepadButton>{
    LogicalKeyboardKey.gameButtonY: GamepadButton.y,
    LogicalKeyboardKey.gameButtonStart: GamepadButton.start,
    LogicalKeyboardKey.gameButtonSelect: GamepadButton.select,
    LogicalKeyboardKey.gameButtonLeft1: GamepadButton.lb,
    LogicalKeyboardKey.gameButtonRight1: GamepadButton.rb,
    LogicalKeyboardKey.gameButtonLeft2: GamepadButton.lt,
    LogicalKeyboardKey.gameButtonRight2: GamepadButton.rt,
  };

  /// A key from the engine (HardwareKeyboard's handler): one of Android's controller keys the
  /// app has no use for becomes the button's key above. Its own repeats are left out: the
  /// button repeats here, as every controller's does. Public for the tests.
  @visibleForTesting
  bool nativeKey(KeyEvent event) {
    final button = _nativeButtons[event.logicalKey];
    if (button == null || !AppSettings.gamepad.value) return false;
    // (HardwareKeyboard takes no other key while it hands this one round: it goes in right after)
    if (event is KeyDownEvent) scheduleMicrotask(() => press(button, down: true, by: 'key'));
    if (event is KeyUpEvent) scheduleMicrotask(() => press(button, down: false, by: 'key'));
    return true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) letGoOfAll();
  }
}

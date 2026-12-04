import 'package:flutter/material.dart';

import '../../core/layout.dart';
import '../../core/theme.dart';
import '../../core/tv_theme.dart';
import '../../data/app_settings.dart';
import '../../data/profiles/profiles.dart';
import '../../dpad/dpad_root.dart' show backBindings;
import '../../dpad/dpad_traversal.dart';
import '../../dpad/input_mode_tracker.dart' show InputMode, InputModeTracker;
import '../../widgets/common.dart';

/// "Who's watching?": the profiles, up to five, as a row of pictures. OK on one watches as it
/// (another profile than the one in use: VyseTV starts again with its data in place). Manage
/// profiles names them, colours them, removes them, and says whether this asks as VyseTV opens.
///
/// [atStart]: shown as VyseTV opens; picking the profile in use (or Back) goes on to [then].
class WhoIsWatchingPage extends StatefulWidget {
  const WhoIsWatchingPage({super.key, this.atStart = false, this.then});
  final bool atStart;
  final Widget Function()? then;

  @override
  State<WhoIsWatchingPage> createState() => _WhoIsWatchingPageState();
}

class _WhoIsWatchingPageState extends State<WhoIsWatchingPage> {
  bool _manage = false;
  bool _busy = false;
  final _first = FocusNode(debugLabel: "Who's watching: the profile in use");

  @override
  void initState() {
    super.initState();
    _focusFirst();
  }

  @override
  void dispose() {
    _first.dispose();
    super.dispose();
  }

  /// With a D-pad, the ring starts on the profile in use.
  void _focusFirst() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (mounted && InputModeTracker.currentMode == InputMode.keyboard && _first.canRequestFocus) _first.requestFocus();
  });

  /// The profiles to show: before a second one is made, just "you".
  List<Profile> get _profiles {
    final l = Profiles.list.value;
    if (l.isNotEmpty) return l;
    return [Profile(id: '', name: _youName, color: 0)];
  }

  String get _youName {
    final n = AppSettings.displayName.value.trim();
    return n.isEmpty || n == 'Guest' ? 'You' : n;
  }

  void _goOn() {
    final next = widget.then;
    if (next == null) {
      Navigator.of(context).maybePop();
      return;
    }
    Navigator.of(context).pushReplacement(PageRouteBuilder(
      transitionDuration: const Duration(milliseconds: 450),
      pageBuilder: (_, _, _) => next(),
      transitionsBuilder: (_, a, _, child) => FadeTransition(opacity: CurvedAnimation(parent: a, curve: Curves.easeOutCubic), child: child),
    ));
  }

  Future<void> _pick(Profile p) async {
    if (_busy) return;
    if (_manage) return _edit(p);
    if (p.id.isEmpty || p.id == Profiles.active.value) return _goOn();
    setState(() => _busy = true);
    final restarted = await Profiles.switchTo(p.id);
    if (restarted || !mounted) return;
    // (an iPhone, an Apple TV, an LG or a Samsung TV: VyseTV can't start itself again)
    await showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierDismissible: false,
      builder: (context) => _Box(
        title: 'Open VyseTV again',
        body: [
          Text("VyseTV closes now. Open it again and you're watching as ${p.name}.", style: TextStyle(color: VyseColors.textDim, height: 1.4)),
        ],
        actions: [PillButton(primary: true, icon: Icons.check_rounded, label: 'Close VyseTV', onTap: () => Navigator.of(context).pop())],
      ),
    );
    Profiles.quit();
  }

  Future<void> _add() async {
    final made = await showDialog<bool>(context: context, useRootNavigator: true, builder: (_) => _ProfileDialog(youName: _youName));
    if (made == true && mounted) setState(() {});
  }

  Future<void> _edit(Profile p) async {
    if (p.id.isEmpty) return _add(); // ("you", before there are profiles: make the first)
    await showDialog<bool>(context: context, useRootNavigator: true, builder: (_) => _ProfileDialog(profile: p, youName: _youName));
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final phone = Layout.isPhone(context);
    final size = phone ? 92.0 : (tvLook ? 132.0 : 120.0);
    return CallbackShortcuts(
      // Back: out of Manage profiles first; as VyseTV opens, on as the profile in use
      bindings: backBindings(() {
        if (_manage) {
          setState(() => _manage = false);
        } else {
          _goOn();
        }
      }),
      child: ColoredBox(
        color: VyseColors.bg,
        child: SafeArea(
          child: ValueListenableBuilder<List<Profile>>(
            valueListenable: Profiles.list,
            builder: (context, _, _) {
              final profiles = _profiles;
              final more = Profiles.list.value.length < Profiles.most;
              return Center(
                child: SingleChildScrollView(
                  padding: EdgeInsets.symmetric(horizontal: phone ? 18 : 48, vertical: 30),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _manage ? 'Manage profiles' : "Who's watching?",
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: phone ? 26 : 38, fontWeight: FontWeight.w800, letterSpacing: -.8),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _manage
                            ? 'Pick a profile to rename it, change its colour or remove it'
                            : 'Each profile has its own Continue watching, lists, settings and Trakt, Simkl and AniList',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 14, color: VyseColors.textDim),
                      ),
                      SizedBox(height: phone ? 28 : 44),
                      DpadRail(
                        child: Wrap(
                          alignment: WrapAlignment.center,
                          spacing: phone ? 16 : 28,
                          runSpacing: 22,
                          children: [
                            for (final p in profiles)
                              _Tile(
                                name: p.name,
                                color: Color(Profiles.colors[p.color % Profiles.colors.length]),
                                size: size,
                                inUse: p.id.isEmpty || p.id == Profiles.active.value,
                                editing: _manage,
                                focusNode: p.id.isEmpty || p.id == Profiles.active.value ? _first : null,
                                onTap: () => _pick(p),
                              ),
                            if (more)
                              _Tile(name: 'Add profile', size: size, add: true, onTap: _add),
                          ],
                        ),
                      ),
                      SizedBox(height: phone ? 30 : 46),
                      if (_busy)
                        const SizedBox.square(dimension: 26, child: CircularProgressIndicator(strokeWidth: 2.4))
                      else
                        Wrap(
                          alignment: WrapAlignment.center,
                          spacing: 12,
                          runSpacing: 12,
                          children: [
                            PillButton(
                              icon: _manage ? Icons.check_rounded : Icons.edit_outlined,
                              label: _manage ? 'Done' : 'Manage profiles',
                              onTap: () => setState(() => _manage = !_manage),
                            ),
                            if (_manage && Profiles.list.value.length > 1)
                              ValueListenableBuilder<bool>(
                                valueListenable: Profiles.ask,
                                builder: (context, ask, _) => PillButton(
                                  icon: ask ? Icons.check_box_rounded : Icons.check_box_outline_blank_rounded,
                                  label: 'Ask when VyseTV opens',
                                  onTap: () => Profiles.setAsk(!ask),
                                ),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// One profile's picture and name (or Add profile).
class _Tile extends StatelessWidget {
  const _Tile({required this.name, required this.size, required this.onTap, this.color, this.inUse = false, this.editing = false, this.add = false, this.focusNode});
  final String name;
  final Color? color;
  final double size;
  final bool inUse;
  final bool editing;
  final bool add;
  final FocusNode? focusNode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Pressable(
    onTap: onTap,
    focusNode: focusNode,
    tooltip: add ? 'Add profile' : (editing ? 'Edit $name' : name),
    focusRadius: 18,
    focusInset: const EdgeInsets.only(bottom: 34),
    builder: (context, hovered, pressed) => SizedBox(
      width: size,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedScale(
            scale: pressed ? .96 : (hovered ? 1.05 : 1),
            duration: const Duration(milliseconds: 160),
            child: Container(
              width: size,
              height: size,
              decoration: BoxDecoration(
                color: add ? VyseColors.ink.withValues(alpha: hovered ? .12 : .06) : color,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: hovered ? VyseColors.ink : (add ? VyseColors.stroke : Colors.transparent), width: hovered ? 2.5 : 1),
                gradient: add || color == null
                    ? null
                    : LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [color!, Color.lerp(color, Colors.black, .35)!]),
              ),
              alignment: Alignment.center,
              child: add
                  ? Icon(Icons.add_rounded, size: size * .42, color: VyseColors.textDim)
                  : Stack(alignment: Alignment.center, children: [
                      Text(
                        name.characters.first.toUpperCase(),
                        style: TextStyle(fontSize: size * .44, fontWeight: FontWeight.w800, color: Colors.white),
                      ),
                      if (editing)
                        Positioned.fill(
                          child: DecoratedBox(
                            decoration: BoxDecoration(color: Colors.black.withValues(alpha: .45), borderRadius: BorderRadius.circular(16)),
                            child: Icon(Icons.edit_rounded, size: size * .3, color: Colors.white),
                          ),
                        ),
                    ]),
            ),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 24,
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14.5, fontWeight: inUse ? FontWeight.w700 : FontWeight.w500, color: hovered || inUse ? VyseColors.text : VyseColors.textDim),
            ),
          ),
        ],
      ),
    ),
  );
}

/// Make a profile, or change one ([profile]): its name and colour; a new one can start with the
/// settings and addons of the profile in use; one that isn't in use can be removed.
class _ProfileDialog extends StatefulWidget {
  const _ProfileDialog({this.profile, required this.youName});
  final Profile? profile;
  final String youName;

  @override
  State<_ProfileDialog> createState() => _ProfileDialogState();
}

class _ProfileDialogState extends State<_ProfileDialog> {
  late final _name = TextEditingController(text: widget.profile?.name ?? '');
  late int _color = widget.profile?.color ?? (Profiles.list.value.length.clamp(1, Profiles.colors.length - 1));
  bool _copy = true;
  bool _busy = false;

  bool get _new => widget.profile == null;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy) return;
    final name = _name.text.trim();
    setState(() => _busy = true);
    if (_new) {
      final keys = {for (final k in AppSettings.keys) if (!k.startsWith('profile.')) k};
      await Profiles.add(name, color: _color, copySettings: _copy, settingKeys: keys, youName: widget.youName);
    } else {
      await Profiles.rename(widget.profile!.id, name: name.isEmpty ? null : name, color: _color);
    }
    if (mounted) Navigator.of(context).pop(true);
  }

  Future<void> _remove() async {
    final p = widget.profile!;
    final sure = await showDialog<bool>(
      context: context,
      useRootNavigator: true,
      builder: (context) => _Box(
        title: 'Remove ${p.name}?',
        body: [
          Text('Its Continue watching, lists, history, settings and sign-ins go with it. This can\'t be undone.',
              style: TextStyle(color: VyseColors.textDim, height: 1.4)),
        ],
        actions: [
          PillButton(icon: Icons.close_rounded, label: 'Keep it', onTap: () => Navigator.of(context).pop(false)),
          PillButton(primary: true, icon: Icons.delete_outline_rounded, label: 'Remove', onTap: () => Navigator.of(context).pop(true)),
        ],
      ),
    );
    if (sure != true) return;
    await Profiles.remove(p.id);
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.profile;
    final inUse = p != null && p.id == Profiles.active.value;
    final from = Profiles.current?.name ?? widget.youName;
    return _Box(
      title: _new ? 'Add a profile' : 'Edit ${p!.name}',
      body: [
        TextField(
          controller: _name,
          maxLength: 20,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(labelText: 'Name', counterText: ''),
          onSubmitted: (_) => _save(),
        ),
        const SizedBox(height: 18),
        Text('Colour', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: VyseColors.textDim)),
        const SizedBox(height: 10),
        DpadRail(
          child: Wrap(spacing: 10, runSpacing: 10, children: [
            for (var i = 0; i < Profiles.colors.length; i++)
              Pressable(
                tooltip: 'Colour ${i + 1}',
                focusRadius: 99,
                onTap: () => setState(() => _color = i),
                builder: (context, hovered, _) => Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: Color(Profiles.colors[i]),
                    shape: BoxShape.circle,
                    border: Border.all(color: i == _color ? Colors.white : (hovered ? VyseColors.ink : Colors.transparent), width: 2.5),
                  ),
                  child: i == _color ? const Icon(Icons.check_rounded, size: 18, color: Colors.white) : null,
                ),
              ),
          ]),
        ),
        if (_new) ...[
          const SizedBox(height: 18),
          Pressable(
            onTap: () => setState(() => _copy = !_copy),
            focusRadius: 10,
            builder: (context, hovered, _) => Row(children: [
              Icon(_copy ? Icons.check_box_rounded : Icons.check_box_outline_blank_rounded, color: _copy ? VyseColors.accent : VyseColors.textDim),
              const SizedBox(width: 10),
              Expanded(
                child: Text("Start with $from's settings and addons (not their history or sign-ins)",
                    style: TextStyle(fontSize: 13.5, color: hovered ? VyseColors.text : VyseColors.textDim)),
              ),
            ]),
          ),
        ],
      ],
      actions: [
        if (!_new && !inUse) PillButton(icon: Icons.delete_outline_rounded, label: 'Remove', onTap: _remove),
        PillButton(icon: Icons.close_rounded, label: 'Cancel', onTap: () => Navigator.of(context).pop(false)),
        PillButton(primary: true, icon: Icons.check_rounded, label: _new ? 'Add' : 'Save', onTap: _save),
      ],
    );
  }
}

/// A dialog in the app's look, its buttons in a row a remote moves along.
class _Box extends StatelessWidget {
  const _Box({required this.title, required this.body, required this.actions});
  final String title;
  final List<Widget> body;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => AlertDialog(
    backgroundColor: VyseColors.surface,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    title: Text(title, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800)),
    content: SizedBox(width: 420, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: body)),
    actions: [DpadRail(child: Wrap(spacing: 10, runSpacing: 10, alignment: WrapAlignment.end, children: actions))],
  );
}

/// Opens Who's watching? over the app (Settings > Account > Profiles).
Future<void> openProfiles(BuildContext context) => Navigator.of(context, rootNavigator: true).push(PageRouteBuilder(
  transitionDuration: const Duration(milliseconds: 320),
  reverseTransitionDuration: const Duration(milliseconds: 220),
  pageBuilder: (_, _, _) => const WhoIsWatchingPage(),
  transitionsBuilder: (_, a, _, child) => FadeTransition(opacity: a, child: child),
));

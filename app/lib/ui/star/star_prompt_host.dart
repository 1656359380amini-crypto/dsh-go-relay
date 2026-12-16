// When the star prompt comes up: the record says it is due (half an hour in front; then 2, 5, 10, 20 hours after 「下次再说」),
// and for three seconds the person has been idle in the chat — the app in
// front, nothing over the chat, the drawer closed, the conversation on screen
// not running, nothing waiting on them, no phone control, no dictation, no
// typing — and nothing else asked for their attention in this launch.
// Otherwise it looks again when any of that changes, or a minute later.
// The one-month ask comes the same way, once, for everyone (even those who
// starred), in place of a regular ask that would be due with it.
//
// Lives with the home shell, so first run is over. With the release switch
// off this draws nothing and does nothing.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../launch/launch_state.dart' show LaunchController;
import '../../state/notify_state.dart' show launchNoticeShownProvider;
import '../../state/star_prompt.dart';
import 'star_prompt_dialog.dart';

/// Lives with the home shell; draws nothing.
///
/// GitHub star prompts are disabled in this build: the host never schedules a
/// look or shows a dialog, and [build] returns an empty box.
class StarPromptHost extends ConsumerStatefulWidget {
  const StarPromptHost({super.key, this.drawer, this.quickPanel});

  /// The shell's drawer (0: closed). Open, nothing comes up.
  final ValueListenable<double>? drawer;

  /// The shell's 快捷入口 panel, the same.
  final ValueListenable<double>? quickPanel;

  @override
  ConsumerState<StarPromptHost> createState() => _StarPromptHostState();
}

class _StarPromptHostState extends ConsumerState<StarPromptHost> {
  bool _on = false;
  Timer? _settle;
  Timer? _again;
  bool _showing = false;

  @override
  void initState() {
    super.initState();
    // Star prompts are disabled: do not listen, tick or arm any timer.
  }

  @override
  void dispose() {
    _settle?.cancel();
    _again?.cancel();
    super.dispose();
  }

  bool get _month => ref.read(starPromptProvider.notifier).monthDue;

  /// Due, nothing else asked in this launch, and the person idle as far as
  /// app state tells.
  bool get _wanted =>
      (_month || ref.read(starPromptProvider.notifier).due) &&
      !ref.read(launchNoticeShownProvider) &&
      ref.read(starPromptSceneProvider).quietAt(ref.read(starPromptClockProvider)());

  void _check() {
    if (_showing) return;
    if (!_wanted) {
      _settle?.cancel();
      _settle = null;
      return;
    }
    if (_settle != null) return;
    // Decoded by the time it comes up.
    unawaited(
      precacheImage(AssetImage(_month ? StarPromptDialog.monthAssetFor(context) : StarPromptDialog.asset), context),
    );
    _settle = Timer(StarPromptRules.settle, _maybeShow);
  }

  void _maybeShow() {
    _settle = null;
    if (!_on) return;
    if (!mounted || _showing || !_wanted) return;
    // What only the page knows: the drawer, the keyboard (the window's own
    // inset: a Scaffold above may have taken it out of the MediaQuery), the
    // launch screen still playing. The next look is at most a minute away.
    if ((widget.drawer?.value ?? 0) != 0 ||
        (widget.quickPanel?.value ?? 0) != 0 ||
        View.of(context).viewInsets.bottom > 0 ||
        LaunchController.active.value != null) {
      return;
    }
    _showing = true;
    final record = ref.read(starPromptProvider);
    final controller = ref.read(starPromptProvider.notifier);
    final month = _month;
    if (month) {
      _again?.cancel();
      unawaited(controller.monthShown());
    } else {
      unawaited(controller.shown());
    }
    unawaited(
      showStarPrompt(
        context,
        hours: record.used.inHours,
        ask: record.shows,
        month: month,
      ).whenComplete(() => _showing = false),
    );
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

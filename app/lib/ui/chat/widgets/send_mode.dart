// How a message sent while a turn runs should land (插话 / 停下先处理 / 排队):
// the sheet a long press on send opens, or the glass toolbar that rises above
// the composer instead where `AppMotion.dynamicToolbar` is on. DSH's chat and
// an external agent's share both.

import 'package:flutter/material.dart';

import '../../../l10n/l10n.dart';
import '../../../state/chat_state.dart' show SendMode;
import '../../common/app_sheet.dart';
import '../../common/edge_fade.dart';
import '../../common/pressable.dart';
import '../../common/sheet_title_bar.dart';
import '../../settings/settings_widgets.dart' show SettingsTile;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';

/// The ways a message can land on a running DSH turn.
const allSendModes = {SendMode.steer, SendMode.interrupt, SendMode.queue};

/// The send-mode sheet, offering [modes]; null when it was closed without a pick.
Future<SendMode?> showSendModeSheet(BuildContext context, {Set<SendMode> modes = allSendModes}) =>
    showAppSheet<SendMode>(
      context,
      builder: (sheet) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(appL10n.chatSendMode),
            SheetGroup(
              margin: const EdgeInsets.symmetric(horizontal: SheetTitleBar.inset),
              children: [
                for (final (mode, icon, title, subtitle) in [
                  (SendMode.steer, AppIcons.steer, appL10n.chatSteer, appL10n.chatSteerHint),
                  (SendMode.interrupt, AppIcons.interrupt, appL10n.chatInterruptAndSend, appL10n.chatInterruptHint),
                  (SendMode.queue, AppIcons.queued, appL10n.chatQueue, appL10n.chatQueueHint),
                ].where((row) => modes.contains(row.$1)))
                  SettingsTile(
                    tinted: false,
                    chevron: false,
                    icon: icon,
                    title: title,
                    subtitle: subtitle,
                    onTap: () => Navigator.pop(sheet, mode),
                  ),
              ],
            ),
            const SizedBox(height: 20),
          ],
        ),
      ),
    );

/// Compact floating glass capsule expanded directly above the composer when
/// long-pressing send during a running turn (gated by `AppMotion.dynamicToolbar`).
class SendModeToolbar extends StatelessWidget {
  const SendModeToolbar({super.key, required this.onPick, this.modes = allSendModes});

  final ValueChanged<SendMode> onPick;

  /// The ways offered: an agent that cannot be told mid-turn has no 插话.
  final Set<SendMode> modes;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final items = [
      (SendMode.steer, AppIcons.steer, l10n.chatSteer, l10n.chatSteerHint, colors.primary, true),
      (SendMode.interrupt, AppIcons.interrupt, l10n.chatInterruptAndSend, l10n.chatInterruptHint, dsh.warning, false),
      (SendMode.queue, AppIcons.queued, l10n.chatQueue, l10n.chatQueueHint, colors.onSurfaceVariant, false),
    ].where((item) => modes.contains(item.$1));
    return Align(
      alignment: AlignmentDirectional.centerEnd,
      child: Semantics(
        container: true,
        label: l10n.chatSendMode,
        child: GlassSurface(
          key: const ValueKey('send-mode-toolbar'),
          tier: GlassTier.chrome,
          stadium: true,
          padding: const EdgeInsets.all(5),
          child: Material(
            type: MaterialType.transparency,
            child: HorizontalEdgeFade(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4,
                  children: [
                    for (final (mode, icon, label, hint, iconColor, highlight) in items)
                      Tooltip(
                        message: hint,
                        child: Semantics(
                          button: true,
                          label: label,
                          hint: hint,
                          excludeSemantics: true,
                          onTap: () => onPick(mode),
                          child: Pressable(
                            child: InkWell(
                              key: ValueKey('send-mode-${mode.name}'),
                              customBorder: const StadiumBorder(),
                              onTap: () => onPick(mode),
                              child: Container(
                                constraints: const BoxConstraints(minHeight: 36),
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                decoration: highlight
                                    ? ShapeDecoration(
                                        color: colors.primary.withValues(alpha: 0.1),
                                        shape: const StadiumBorder(),
                                      )
                                    : null,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  spacing: 6,
                                  children: [
                                    Icon(icon, size: 16, color: iconColor),
                                    Text(
                                      label,
                                      maxLines: 1,
                                      softWrap: false,
                                      style: theme.textTheme.labelMedium?.copyWith(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                        color: colors.onSurface,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

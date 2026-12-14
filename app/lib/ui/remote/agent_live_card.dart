// 「正在运行」: the agent sessions alive on the Host right now, each with what
// it is doing and a way to end it. An agent's process starts when a chat
// needs it and is ended here, by its conversation's details, or by the Host
// once it has idled.
//
// ```
//     正在运行                                   全部结束
//   ╭ [✳] 修复登录重复提交                  ● 运行中  结束 ╮
//   │      Claude Agent · dsh-app                          │
//   │ [◎] 新对话                            ◌ 空闲    结束 │
//   ╰      Codex · workspace                               ╯
// ```

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/agent_live_state.dart';
import '../../state/session_search.dart' show folderLabel;
import '../chat/agent/agent_mark.dart';
import '../common/app_dialog.dart';
import '../common/list_page_row.dart';
import '../common/status_chip.dart';
import '../features/feature_widgets.dart';
import '../providers/provider_widgets.dart' show FormSmallButton;

/// A live session's state in a word, with its dot.
(StatusTone, String) agentLiveStatus(L10n l10n, String status) => switch (status) {
  'running' => (StatusTone.busy, l10n.agentBackendRunning),
  'requires-action' => (StatusTone.warn, l10n.agentLiveWaiting),
  _ => (StatusTone.idle, l10n.agentLiveIdle),
};

/// Asks before ending sessions that are still working; idle ones just end.
Future<bool> confirmEndAgentSessions(BuildContext context, {required int count, required bool working}) async {
  if (!working) return true;
  final l10n = context.l10n;
  final ok = await showAppDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text(count == 1 ? l10n.agentLiveEndTitle : l10n.agentLiveEndAllTitle(count)),
      content: Text(l10n.agentLiveEndBody),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
        FilledButton(onPressed: () => Navigator.pop(dialog, true), child: Text(l10n.agentLiveEnd)),
      ],
    ),
  );
  return ok ?? false;
}

/// Ends [sessions], asking first when any is mid-turn, and says so if it failed.
Future<void> endAgentSessionsWithNotice(BuildContext context, WidgetRef ref, List<AgentLiveSession> sessions) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final l10n = context.l10n;
  final working = sessions.any((s) => s.status == 'running');
  if (!await confirmEndAgentSessions(context, count: sessions.length, working: working)) return;
  Feel.tick();
  final failure = await endAgentSessions(ref, [for (final s in sessions) s.key]);
  if (failure != null) messenger?.showSnackBar(SnackBar(content: Text(l10n.agentLiveEndFailed(failure))));
}

class AgentLiveCard extends ConsumerStatefulWidget {
  const AgentLiveCard({super.key, required this.live, required this.labelOf});

  final List<AgentLiveSession> live;

  /// An agent's name by its id.
  final String Function(String backendId) labelOf;

  @override
  ConsumerState<AgentLiveCard> createState() => _AgentLiveCardState();
}

class _AgentLiveCardState extends ConsumerState<AgentLiveCard> {
  /// The sessions being ended, by key: their rows wait.
  final _ending = <String>{};

  Future<void> _end(List<AgentLiveSession> sessions) async {
    setState(() => _ending.addAll(sessions.map((s) => s.key)));
    await endAgentSessionsWithNotice(context, ref, sessions);
    if (mounted) setState(() => _ending.removeAll(sessions.map((s) => s.key)));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final live = widget.live;
    if (live.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListPageCard(
            title: l10n.agentLiveTitle,
            children: [
              for (final session in live)
                Builder(
                  builder: (context) {
                    final (tone, state) = agentLiveStatus(l10n, session.status);
                    final label = widget.labelOf(session.backendId);
                    final ending = _ending.contains(session.key);
                    return ListPageRow(
                      leading: AgentMark(id: session.backendId, label: label),
                      title: switch (session.title) {
                        final title? when title.isNotEmpty => title,
                        _ => l10n.commonNewChat,
                      },
                      subtitle: [label, ?folderLabel(session.cwd)].join(' · '),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          AnimatedStatusDot(tone: tone, size: 7),
                          const SizedBox(width: 6),
                          Text(
                            state,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                          ),
                          const SizedBox(width: 4),
                          FormSmallButton(
                            label: l10n.agentLiveEnd,
                            onPressed: ending ? null : () => unawaited(_end([session])),
                          ),
                        ],
                      ),
                      chevron: false,
                    );
                  },
                ),
              if (live.length > 1)
                ListPageRow(
                  title: l10n.agentLiveEndAll,
                  titleStyle: Theme.of(context).textTheme.bodyLarge
                      ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
                  chevron: false,
                  onTap: _ending.isNotEmpty ? null : () => unawaited(_end(live)),
                ),
            ],
          ),
          FeatureNote(l10n.agentLiveNote),
        ],
      ),
    );
  }
}

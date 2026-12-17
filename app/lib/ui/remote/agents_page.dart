// Relay 锁版（2026-12-18）：本版本只跑 DSH 内置引擎。
// 原「Agent」页里的模型渠道（共享 API Key）与其余 Agent（Claude Agent / Codex /
// Antigravity / OpenCode / Gemini CLI / Qwen Code / 自定义 Agent）已整体删除，只留 DSH。
//
// ```
//   Agent
//   本机
//   ╭ [🐋] DSH   DSH Go 自带                              › ╮
//   ╰                                                      ╯
// ```

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/connection_state.dart';
import '../chat/agent/agent_mark.dart';
import '../common/list_page_row.dart';
import '../providers/providers_page.dart';
import '../shell/page_frame.dart';

class AgentsPage extends ConsumerWidget {
  const AgentsPage({super.key});

  static Route<void> route() => MaterialPageRoute<void>(builder: (_) => const AgentsPage());

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final connection = ref.watch(activeConnectionProvider).value;
    return AppPage.list(
      title: l10n.agentsTitle,
      subtitle: connection == null ? null : Text(connection.label, maxLines: 1, overflow: TextOverflow.ellipsis),
      children: [
        ListPageCard(
          children: [
            ListPageRow(
              leading: const AgentMark.dsh(),
              title: l10n.agentBackendDsh,
              subtitle: l10n.agentBackendDshSubtitle,
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const ProvidersPage()),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

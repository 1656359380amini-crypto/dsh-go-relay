// 添加 / 编辑渠道 — replaced by a locked relay station status page.
//
// This build has no add-provider / add-model / custom-Base-URL flow. The page
// keeps [ProviderFormPage]'s constructor so existing call sites still compile,
// but its UI is a plain read-only status page. The model picker symbols
// ([showModelPicker], [ModelPickerSheet], [DiscoveredModel]) stay exported
// because the remote 模型渠道 page uses them.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../relay/relay_billing_sheet.dart' show showRelayBillingSheet;
import '../../relay/relay_memory_sheet.dart' show showRelayMemoryAndCardSheet;
import '../../relay/relay_service.dart';
import '../../state/providers_state.dart';
import '../common/app_sheet.dart';
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/theme.dart';

/// Kept for call sites that open the old "add provider" form; the UI is now a
/// locked-model status page.
class ProviderFormPage extends ConsumerStatefulWidget {
  const ProviderFormPage({super.key, this.existing});

  /// Ignored: no provider can be added or edited in this build.
  final CustomProvider? existing;

  @override
  ConsumerState<ProviderFormPage> createState() => _ProviderFormPageState();
}

class _ProviderFormPageState extends ConsumerState<ProviderFormPage> {
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    return AppPage.list(
      title: '模型渠道',
      subtitle: const Text('云端专属通道 · 模型与线路已锁定'),
      children: [
        SettingsSection(
          title: '当前锁定模型',
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(Icons.lock_rounded, size: 20, color: scheme.primary),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'DeepSeek V4.1 1214',
                              style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              kRelayDefaultModel,
                              style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Text(
                    '当前版本不支持添加模型、添加供应商或自定义 Base URL。请求线路固定为：',
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.6),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    kRelayApiBaseUrl,
                    style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                  ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FilledButton.icon(
                onPressed: () => showRelayBillingSheet(context),
                icon: const Icon(Icons.account_balance_wallet_outlined, size: 19),
                label: const Text('余额与支付宝充值'),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: () => showRelayMemoryAndCardSheet(context),
                icon: const Icon(Icons.menu_book_outlined, size: 19),
                label: const Text('角色卡导入与长期记忆'),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ── Model picker (kept for the remote 模型渠道 page) ────────────────────────

/// The models an endpoint listed, to tick and add. Models already in the form
/// show ticked and can't be unticked here. A short list starts all ticked; a
/// long one (a gateway with hundreds) starts empty, with a search field.
Future<List<DiscoveredModel>?> showModelPicker(
  BuildContext context, {
  required List<DiscoveredModel> candidates,
  required Set<String> added,
  Set<String>? picked,
  String Function(int count)? confirmLabel,
}) => showAppSheet<List<DiscoveredModel>>(
  context,
  isScrollControlled: true,
  builder: (_) => ModelPickerSheet(candidates: candidates, added: added, picked: picked, confirmLabel: confirmLabel),
);

class ModelPickerSheet extends StatefulWidget {
  const ModelPickerSheet({super.key, required this.candidates, required this.added, this.picked, this.confirmLabel});

  final List<DiscoveredModel> candidates;
  final Set<String> added;

  /// What starts ticked; null ticks a short list whole and a long one not at all.
  final Set<String>? picked;

  /// The button's words for a choice of this many; null says they are being added.
  final String Function(int count)? confirmLabel;

  /// Up to this many start ticked; more get a search field.
  static const shortList = 8;

  @override
  State<ModelPickerSheet> createState() => _ModelPickerSheetState();
}

class _ModelPickerSheetState extends State<ModelPickerSheet> {
  late final Set<String> _picked = widget.picked != null
      ? {...widget.picked!}
      : (widget.candidates.length <= ModelPickerSheet.shortList
            ? {
                for (final m in widget.candidates)
                  if (!widget.added.contains(m.id)) m.id,
              }
            : <String>{});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final rows = [
      for (final m in widget.candidates)
        if (!widget.added.contains(m.id)) m,
    ];
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Text(
                l10n.engineProviderSelectModels,
                style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.5),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: rows.length,
                itemBuilder: (context, i) {
                  final m = rows[i];
                  final checked = _picked.contains(m.id);
                  return CheckboxListTile(
                    value: checked,
                    onChanged: (_) => setState(() {
                      if (checked) {
                        _picked.remove(m.id);
                      } else {
                        _picked.add(m.id);
                      }
                    }),
                    title: Text(m.id, maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: m.name != null && m.name != m.id
                        ? Text(
                            m.name!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: colors.textTertiary),
                          )
                        : null,
                    dense: true,
                  );
                },
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
              child: FilledButton(
                onPressed: _picked.isEmpty
                    ? null
                    : () => Navigator.of(context).pop([
                        for (final m in widget.candidates)
                          if (_picked.contains(m.id)) m,
                      ]),
                child: Text(
                  _picked.isEmpty
                      ? l10n.commonAdd
                      : widget.confirmLabel?.call(_picked.length) ?? l10n.engineProviderAddModels(_picked.length),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

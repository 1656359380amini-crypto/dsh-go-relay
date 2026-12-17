// 模型渠道 — locked relay station status page.
//
// This build talks to one relay station only: the channel is fixed to
// [kRelayApiBaseUrl] and the model to [kRelayDefaultModel]. The upstream
// provider list, custom Base URL and add-provider flows are gone; the page
// only shows the locked cloud model and its billing / memory entries.
//
// Public surface kept for callers elsewhere in the app:
// - [ProvidersPage] (constructor unchanged)
// - [LoginCapsule] (used by the remote agent sign-in page)
// - [openProviders]
// - [catalogHasDeepSeek]

import 'package:dsh_client/dsh_client.dart' show ModelCatalog;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../relay/relay_billing_sheet.dart' show showRelayBillingSheet;
import '../../relay/relay_memory_sheet.dart' show showRelayMemoryAndCardSheet;
import '../../relay/relay_service.dart';
import '../../state/settings_state.dart';
import '../onboarding/api_key_page.dart' show maskApiKey;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

class ProvidersPage extends ConsumerWidget {
  const ProvidersPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final settings = ref.watch(settingsProvider);
    final account = ref.watch(relayStationAccountProvider);
    final forcedName = (account?.forcedModelDisplayName ?? '').trim();
    final forcedId = (account?.forcedModel ?? '').trim();
    final modelName = forcedName.isEmpty ? 'DeepSeek V4.1 1214' : forcedName;
    final modelId = forcedId.isEmpty ? kRelayDefaultModel : forcedId;

    return AppPage.list(
      title: '模型渠道',
      subtitle: const Text('云端专属通道 · 模型与线路已锁定'),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
          child: Container(
            padding: const EdgeInsets.fromLTRB(18, 18, 18, 18),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              gradient: LinearGradient(
                colors: [
                  scheme.primary.withValues(alpha: 0.18),
                  scheme.primary.withValues(alpha: 0.06),
                ],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              ),
              border: Border.all(color: scheme.primary.withValues(alpha: 0.25)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: scheme.primary.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Icon(AppIcons.lockActive, color: scheme.primary, size: 24),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('已锁定云端模型', style: theme.textTheme.labelMedium?.copyWith(color: colors.textTertiary)),
                          const SizedBox(height: 2),
                          Text(
                            modelName,
                            style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            modelId,
                            style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: scheme.primary.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(AppIcons.lock, size: 13, color: scheme.primary),
                          const SizedBox(width: 4),
                          Text('已锁定', style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700)),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Text(
                  '本版本仅连接本平台云端中转站，线路与模型由平台统一维护，不支持添加或自定义其他模型渠道，也无法修改 Base URL。',
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant, height: 1.6),
                ),
                const SizedBox(height: 10),
                Text(
                  '当前 Base URL：$kRelayApiBaseUrl',
                  style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                ),
                const SizedBox(height: 4),
                Text(
                  settings.hasApiKey
                      ? '当前专属 Key：${maskApiKey(settings.apiKey)}'
                      : '尚未验证专属 Key，请先完成云端密钥登录。',
                  style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                ),
                if (account != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    '当前余额：\$${account.balanceUsd.toStringAsFixed(4)} · 已用 \$${account.tokenUsedUsd.toStringAsFixed(4)}',
                    style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                  ),
                ],
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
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

/// The small 「登录」 capsule at the end of a row; its right edge is the row's
/// 16dp edge, like the label on the left.
class LoginCapsule extends StatelessWidget {
  const LoginCapsule({super.key, required this.onPressed, this.semanticLabel});

  final VoidCallback? onPressed;
  final String? semanticLabel;

  static const height = 32.0;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: semanticLabel,
      button: true,
      excludeSemantics: semanticLabel != null,
      child: FilledButton.tonal(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, height),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.standard,
          shape: const StadiumBorder(),
          textStyle: Theme.of(context).textTheme.labelLarge,
        ),
        child: const Text('登录'),
      ),
    );
  }
}

/// For callers outside this page (the model sheet, onboarding).
void openProviders(BuildContext context) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const ProvidersPage()));

/// A remote engine's catalog lists DeepSeek models (account or API Key).
bool catalogHasDeepSeek(ModelCatalog? catalog) =>
    catalog?.groups.any((g) => g.id.startsWith('deepseek') && g.models.isNotEmpty) ?? false;

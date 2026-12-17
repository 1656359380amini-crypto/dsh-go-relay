import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../relay/relay_billing_sheet.dart' show showRelayBillingSheet;
import '../../relay/relay_key_login_page.dart';
import '../../relay/relay_memory_sheet.dart' show showRelayMemoryAndCardSheet;
import '../../relay/relay_service.dart' show relayStationAccountProvider;
import '../../state/settings_state.dart';
import '../chat/balance_widgets.dart' show BalanceSettingsLine;
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../onboarding/api_key_page.dart' show maskApiKey;
import '../settings/credential_recovery_dialog.dart';
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// 账号: this relay build has exactly one way in — the station-issued API Key.
///
/// The upstream DeepSeek account (browser sign-in) surfaces were removed:
/// there is no account card, no 「用 DeepSeek 账号登录」 button and no
/// AccountPhase view any more. Signing out / switching keys never removes
/// local chats, cards or memories (only the credential is cleared).
class AccountPage extends ConsumerWidget {
  const AccountPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    return AppPage.list(
      title: context.l10n.engineAccountTitle,
      children: [
        // Relay station entries: balance + Alipay top-up, and card import +
        // long-term memory. Signing out or switching keys never removes local
        // chats, cards or memories (only the credential is cleared).
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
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
        SettingsSection(
          title: 'API Key',
          children: [
            SettingsTile(
              icon: AppIcons.apiKey,
              title: '专属访问 Key',
              value: settings.hasApiKey
                  ? Text(maskApiKey(settings.apiKey), style: AppType.monoLabel(color: Theme.of(context).colorScheme.onSurfaceVariant))
                  : Text(context.l10n.commonNotSet, style: TextStyle(color: DshColors.of(context).textTertiary)),
              onTap: () => manageApiKey(context, ref),
            ),
            if (settings.hasApiKey) const BalanceSettingsLine(),
          ],
        ),
        if (!settings.hasApiKey) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: FilledButton(
              onPressed: () => openRelayKeyLogin(context),
              child: const Text('用 API Key 登录'),
            ),
          ),
        ] else ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: OutlinedButton(
              onPressed: () => openRelayKeyLogin(context),
              child: const Text('换一个 API Key 登录'),
            ),
          ),
          Center(
            child: TextButton.icon(
              onPressed: () => _confirmKeySignOut(context, ref),
              icon: const Icon(AppIcons.logout, size: 19),
              label: const Text('退出登录'),
              style: TextButton.styleFrom(foregroundColor: DshColors.of(context).danger),
            ),
          ),
        ],
        const SizedBox(height: 16),
      ],
    );
  }
}

void openRelayKeyLogin(BuildContext context) {
  Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const RelayKeyLoginPage()));
}

Future<void> _confirmKeySignOut(BuildContext context, WidgetRef ref) async {
  final ok = await showAppDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: const Text('退出登录'),
      content: const Text('退出后将清除本机的 API Key；本地对话记录、角色卡与长期记忆都不会删除。'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(context.l10n.commonCancel)),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: DshColors.of(dialog).danger,
            foregroundColor: DshColors.of(dialog).onDanger,
          ),
          onPressed: () => Navigator.pop(dialog, true),
          child: Text(context.l10n.commonSignOut),
        ),
      ],
    ),
  );
  if (ok != true || !context.mounted) return;
  ref.read(relayStationAccountProvider.notifier).setAccount(null);
  await ref.read(settingsProvider.notifier).setApiKey('');
}

/// No key: the key page. A key: a sheet to replace or clear it.
Future<void> manageApiKey(BuildContext context, WidgetRef ref) async {
  final l10n = context.l10n;
  void push(Widget page) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  if (!ref.read(settingsProvider).hasApiKey) {
    push(const RelayKeyLoginPage());
    return;
  }
  final action = await showAppSheet<String>(
    context,
    builder: (sheet) => SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SheetHeader('API Key'),
          SheetGroup(
            margin: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            children: [
              SettingsTile(
                icon: AppIcons.edit,
                tinted: false,
                title: l10n.engineAccountReplaceKey,
                chevron: false,
                onTap: () => Navigator.pop(sheet, 'replace'),
              ),
              SettingsTile(
                icon: AppIcons.delete,
                tinted: false,
                danger: true,
                title: l10n.commonClear,
                chevron: false,
                onTap: () => Navigator.pop(sheet, 'clear'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
  if (!context.mounted) return;
  switch (action) {
    case 'replace':
      push(const RelayKeyLoginPage());
    case 'clear':
      final ok = await showAppDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: Text(l10n.engineAccountClearKeyTitle),
          content: Text(l10n.engineAccountClearKeyBody),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: DshColors.of(dialog).danger,
                foregroundColor: DshColors.of(dialog).onDanger,
              ),
              onPressed: () => Navigator.pop(dialog, true),
              child: Text(l10n.commonClear),
            ),
          ],
        ),
      );
      if (ok != true) return;
      try {
        ref.read(relayStationAccountProvider.notifier).setAccount(null);
        await ref.read(settingsProvider.notifier).setApiKey('');
      } catch (e) {
        if (!context.mounted || !await offerCredentialRecovery(context, ref, e)) rethrow;
      }
  }
}

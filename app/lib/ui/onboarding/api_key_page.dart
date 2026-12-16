import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../relay/relay_key_login_page.dart';

/// Removes whitespace a copy/paste may have picked up; keys never contain spaces.
String normalizeApiKey(String raw) => raw.replaceAll(RegExp(r'\s'), '');

/// Light, non-blocking checks: DeepSeek keys start with `sk-`, but other
/// OpenAI-compatible keys are allowed through with a warning.
String? apiKeyWarning(String key) {
  if (key.isEmpty) return null;
  if (!key.startsWith('sk-')) return appL10n.shellApiKeyPrefixWarning;
  if (key.length < 20) return appL10n.shellApiKeyIncompleteWarning;
  return null;
}

/// Short masked form for display: `sk-…a3f9`.
String maskApiKey(String key) {
  final k = key.trim();
  if (k.isEmpty) return '';
  if (k.length <= 8) return '••••';
  final head = k.startsWith('sk-') ? 'sk-' : k.substring(0, 2);
  return '$head…${k.substring(k.length - 4)}';
}

/// Relay station key entry, used by onboarding and by settings ("更换 API Key").
///
/// Only the public constructor and the top-level helpers above are kept from
/// the upstream page; the widget itself delegates to [RelayKeyLoginPage].
class ApiKeyPage extends ConsumerStatefulWidget {
  const ApiKeyPage({super.key, this.onDone, this.onboarding = true, this.onBack});

  /// Onboarding: called after the relay key verifies. Settings: null, the
  /// page pops itself.
  final VoidCallback? onDone;

  /// Onboarding only: shows a back button that returns to the sign-in choice.
  final VoidCallback? onBack;

  /// Shows "稍后设置" and no back button.
  final bool onboarding;

  @override
  ConsumerState<ApiKeyPage> createState() => _ApiKeyPageState();
}

class _ApiKeyPageState extends ConsumerState<ApiKeyPage> {
  @override
  Widget build(BuildContext context) {
    // The upstream key-entry flow is replaced by the relay station key gate.
    // Switching keys never touches local chats, tavern cards, or memories.
    return RelayKeyLoginPage(onVerified: widget.onDone);
  }
}

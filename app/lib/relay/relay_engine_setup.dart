// Brings the relay station in as the engine's only model route.
//
// The upstream DeepSeek adapter (`llm-deepseek`) talks to api.deepseek.com
// with `DEEPSEEK_API_KEY`. A relay station key (`sk-relay-...`) is not valid
// there, so every message failed to connect.
//
// Here we register a hand-declared pi-ai route (OpenAI-compatible
// /v1/chat/completions) pointing at the relay station, store the key under
// its own credential reference, and pin the default model to it. The legacy
// DEEPSEEK_API_KEY credential is cleared so the built-in 「DeepSeek API」
// catalog disappears from the model picker.

import 'package:dsh_client/dsh_client.dart';

import 'relay_service.dart';

/// The reasoning levels offered for the relay model (pi-ai thinking ids).
const Map<String, String?> kRelayModelEfforts = {'off': null, 'low': 'low', 'high': 'high', 'max': 'max'};

const String kRelayModelEffort = 'high';

/// Makes the relay route and its key the engine's only working model path.
///
/// Idempotent: every call writes the same profile / key / default model.
Future<void> ensureRelayEngine(DshClient client, String rawKey) async {
  final key = rawKey.trim();
  if (!RelayService.isStationKey(key)) {
    await clearRelayEngine(client);
    return;
  }
  String modelId = kRelayDefaultModel;
  String modelName = 'DeepSeek-V4.1-Flash-1214';
  try {
    final info = await RelayService.verifyKey(key);
    if (info.forcedModel.trim().isNotEmpty) modelId = info.forcedModel.trim();
    if (info.forcedModelDisplayName.trim().isNotEmpty) {
      modelName = info.forcedModelDisplayName.trim();
    }
  } catch (_) {
    // Offline or transient network failure during engine boot: fall back to
    // the cached forced model so the relay route and key still get registered.
    try {
      final cached = (await RelayService.getForcedModel()).trim();
      if (cached.isNotEmpty) modelId = cached;
    } catch (_) {}
  }

  // The station key gets its own credential reference; never the
  // DEEPSEEK_API_KEY the official adapter reads.
  await client.setProviderKey(key, ref: kRelayApiKeyRef);

  await client.saveProvider(
    ProviderProfile(
      route: kRelayRouteId,
      displayName: '中转站',
      api: 'openai-completions',
      baseUrl: kRelayApiBaseUrl,
      apiKeyEnv: kRelayApiKeyRef,
      headers: await RelayService.buildClientHeaders(),
      models: [
        ProviderModelSpec(
          id: modelId,
          name: modelName,
          contextWindow: 1048576,
          maxTokens: 128000,
          input: const ['text'],
          extra: const {'reasoningEfforts': kRelayModelEfforts},
        ),
      ],
    ),
  );

  // Pin the default model to the relay route.
  try {
    final described = await client.describeSettings();
    final view = described.namespaces['agent-default-model'];
    await client.mutateSettingsView(
      'agent-default-model',
      [
        SettingsOp.set(['provider'], kRelayRouteId),
        SettingsOp.set(['model'], modelId),
        SettingsOp.set(['reasoningEffort'], kRelayModelEffort),
      ],
      expectedRevision: view?.revision,
      writable: view?.writable ?? true,
    );
  } catch (_) {
    // The adapter's own default selection still points at the relay group.
  }

  // Drop the official DeepSeek credential so the built-in 「DeepSeek API」
  // models no longer show in the model picker.
  try {
    await client.clearProviderKey();
  } catch (_) {}
}

/// Logout: remove the relay credential and route so nothing can call a model
/// until a key is logged in again.
Future<void> clearRelayEngine(DshClient client) async {
  try {
    await client.clearProviderKey(ref: kRelayApiKeyRef);
  } catch (_) {}
  try {
    await client.removeProvider(kRelayRouteId);
  } catch (_) {}
  try {
    await client.clearProviderKey();
  } catch (_) {}
}

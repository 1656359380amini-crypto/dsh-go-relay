// 添加 / 编辑一个模型渠道: the service (a known one, or an address of the
// person's own), its key and models, then who runs on it. A new channel is
// handed to the agents ticked once it is saved; an existing one's switches
// act at once. The Host keeps the key; after saving only its last characters
// come back. DSH keeps its keys itself, so it takes the channel only while
// the key is typed here.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart' hide SettingsSection;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/agent_backend_state.dart';
import '../../state/model_channels_state.dart';
import '../../state/providers_state.dart' show normalizeProviderKey;
import '../bots/bot_sheets.dart' show confirmDelete;
import '../chat/agent/agent_mark.dart';
import '../common/capsule_chip.dart';
import '../common/discard_guard.dart';
import '../common/field_paste.dart';
import '../common/list_page_row.dart';
import '../common/smooth_size.dart';
import '../features/feature_widgets.dart';
import '../providers/provider_widgets.dart';
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'agent_sign_in_page.dart' show AgentRowSpinner;

const _dsh = 'dsh';

class ModelChannelPage extends ConsumerStatefulWidget {
  const ModelChannelPage({super.key, this.existing, required this.targets, this.forBackend});

  /// The channel being edited; its key is typed again only to change it.
  final ModelChannel? existing;
  final List<ModelChannelTarget> targets;

  /// The agent the channel is being added for: ticked from the start.
  final String? forBackend;

  @override
  ConsumerState<ModelChannelPage> createState() => _ModelChannelPageState();
}

class _ModelChannelPageState extends ConsumerState<ModelChannelPage> with FieldPaste<ModelChannelPage> {
  late ModelChannel? _channel = widget.existing;

  /// Null: an address of the person's own.
  ChannelPreset? _preset;
  var _protocol = channelProtocols.first;
  final _name = TextEditingController();
  final _url = TextEditingController();
  final _key = TextEditingController();
  final _models = TextEditingController();
  var _obscure = true;
  var _saving = false;
  String? _urlError;
  String? _keyError;
  String? _modelError;
  String? _error;

  /// A new channel: who gets it once it is saved.
  final _staged = <String>{};

  /// An existing one: the switch that is being flipped.
  String? _busy;

  late final Listenable _edits = Listenable.merge([_name, _url, _key, _models]);
  late String _clean;

  bool get _new => _channel == null;

  /// Several addresses that match no known service (made elsewhere): shown, not edited here.
  bool get _locked => !_new && _preset == null && _channel!.endpoints.length > 1;

  String _signature() => jsonEncode([_preset?.id, _protocol, _name.text, _url.text, _key.text, _models.text]);

  @override
  void initState() {
    super.initState();
    final channel = _channel;
    if (channel == null) {
      _fill(channelPresets.first);
      final first = widget.forBackend;
      if (first != null) _staged.add(first);
    } else {
      _preset = presetOf(channel);
      _name.text = channel.name;
      _models.text = channel.models.join(', ');
      if (_preset == null && channel.endpoints.isNotEmpty) {
        _protocol = channel.endpoints.keys.first;
        _url.text = channel.endpoints.values.first;
      }
    }
    _clean = _signature();
  }

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    _key.dispose();
    _models.dispose();
    super.dispose();
  }

  void _fill(ChannelPreset? preset) {
    _preset = preset;
    _models.text = preset?.models.join(', ') ?? '';
    _urlError = null;
    _modelError = null;
    _error = null;
    _settleStaged();
  }

  Map<String, String> get _endpoints =>
      _preset?.endpoints ?? (_locked ? _channel!.endpoints : {_protocol: _url.text.trim()});

  List<String> get _modelList => [
    for (final part in _models.text.split(RegExp(r'[,，\n]')))
      if (part.trim().isNotEmpty) part.trim(),
  ];

  String get _channelName => switch (_preset?.name ??
      (_name.text.trim().isNotEmpty ? _name.text.trim() : null) ??
      Uri.tryParse(_url.text.trim())?.host) {
    final name? when name.isNotEmpty => name,
    _ => _url.text.trim(),
  };

  /// Whether [backend] could run on the channel as the form has it; the Host
  /// has the last word once it is saved ([ModelChannel.fits]).
  bool _fits(String backend) {
    final endpoints = _endpoints;
    return switch (backend) {
      _dsh => channelFitsDsh(endpoints, _modelList, preset: _preset),
      'claude' => (endpoints['anthropic'] ?? '').isNotEmpty,
      'codex' => (endpoints['responses'] ?? '').isNotEmpty,
      'acp:agy' => endpoints['gemini'] == '',
      'acp:pi' =>
        _preset?.piProvider != null || (endpoints.values.any((url) => url.isNotEmpty) && _modelList.isNotEmpty),
      _ => false,
    };
  }

  /// A new channel goes to pi by default (it holds many); an agent that runs
  /// on one route is only switched when asked.
  void _settleStaged() {
    if (!_new) return;
    _staged.removeWhere((backend) => !_fits(backend));
    final pi = widget.targets.where((t) => t.backend == 'acp:pi' && t.installed).firstOrNull;
    if (pi != null && _fits('acp:pi')) _staged.add('acp:pi');
    final first = widget.forBackend;
    if (first != null && _fits(first)) _staged.add(first);
  }

  void _say(String text) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));

  Future<void> _paste() async {
    final text = normalizeProviderKey(await readClipboard(say: (message) => setState(() => _keyError = message)) ?? '');
    if (text.isEmpty || !mounted) return;
    _key.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    setState(() => _keyError = null);
  }

  Future<void> _save() async {
    final l10n = context.l10n;
    final key = normalizeProviderKey(_key.text);
    final custom = _preset == null && !_locked;
    setState(() {
      _keyError = _new && key.isEmpty ? l10n.agentApiKeyMissing : null;
      _urlError = custom && _protocol != 'gemini' && _url.text.trim().isEmpty ? l10n.agentApiKeyUrlInvalid : null;
      _modelError = custom && _modelList.isEmpty ? l10n.agentEndpointModelsMissing : null;
      _error = null;
    });
    if (_keyError != null || _urlError != null || _modelError != null) return;
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() => _saving = true);
    final actions = ref.read(modelChannelActionsProvider);
    final staged = {..._staged};
    try {
      var saved = await actions.save(
        id: _channel?.id,
        name: _channelName,
        endpoints: _endpoints,
        models: _modelList,
        key: key.isEmpty ? null : key,
        piProvider: _preset?.piProvider ?? _channel?.piProvider,
      );
      final failed = <String>[];
      for (final backend in staged.where((b) => b != _dsh && saved.fits.contains(b))) {
        try {
          saved = await actions.use(saved.id, backend, on: true);
        } on DshException {
          failed.add(widget.targets.where((t) => t.backend == backend).firstOrNull?.label ?? backend);
        }
      }
      // DSH's route follows the channel: made when asked for, renewed with a new key.
      if (key.isNotEmpty &&
          (staged.contains(_dsh) || saved.dsh != null) &&
          channelFitsDsh(saved.endpoints, saved.models, preset: _preset)) {
        try {
          saved = await actions.giveToDsh(saved, key);
        } on Object {
          failed.add('DSH');
        }
      }
      ref.read(agentBackendsRefreshProvider.notifier).refresh();
      Feel.finished();
      if (!mounted) return;
      if (failed.isNotEmpty) _say(l10n.modelChannelGiveFailed(failed.join('、')));
      Navigator.of(context).pop();
    } on DshException catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        switch (error) {
          case DshRemoteException(code: 'agent-backends/api-key-url-invalid'):
            _urlError = l10n.agentApiKeyUrlInvalid;
          case DshRemoteException(code: 'agent-backends/api-key-invalid'):
            _keyError = l10n.agentApiKeyInvalid;
          default:
            _error = l10n.agentApiKeySaveFailed(error.message);
        }
      });
    }
  }

  /// An existing channel's switch: handed over or taken back at once.
  Future<void> _flip(String backend, bool on) async {
    final channel = _channel!;
    final l10n = context.l10n;
    final actions = ref.read(modelChannelActionsProvider);
    final key = normalizeProviderKey(_key.text);
    if (backend == _dsh && on && key.isEmpty) {
      setState(() => _keyError = l10n.modelChannelDshNeedsKey);
      return;
    }
    setState(() => _busy = backend);
    try {
      final next = backend != _dsh
          ? await actions.use(channel.id, backend, on: on)
          : on
          ? await actions.giveToDsh(channel, key)
          : await actions.takeFromDsh(channel);
      if (!mounted) return;
      Feel.tick();
      setState(() => _channel = next);
      ref.read(agentBackendsRefreshProvider.notifier).refresh();
    } on Object catch (error) {
      if (mounted) _say(l10n.agentApiKeySwitchFailed(error is DshException ? error.message : '$error'));
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _remove() async {
    final channel = _channel!;
    final l10n = context.l10n;
    final sure = await confirmDelete(
      context,
      title: l10n.agentApiKeyRemoveTitle(channel.name),
      body: l10n.modelChannelRemoveBody,
    );
    if (!sure || !mounted) return;
    setState(() => _saving = true);
    try {
      await ref.read(modelChannelActionsProvider).remove(channel);
      ref.read(agentBackendsRefreshProvider.notifier).refresh();
      Feel.thud();
      if (mounted) Navigator.of(context).pop();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = l10n.agentApiKeySaveFailed(error is DshException ? error.message : '$error');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final custom = _preset == null && !_locked;
    final channel = _channel;
    final mono = AppType.mono(size: 15, color: scheme.onSurface, height: 1.4);

    final page = AppPage.list(
      title: _new ? l10n.modelChannelsAdd : channel!.name,
      subtitle: _new ? null : Text(channel!.keyTail == null ? 'API Key' : 'API Key …${channel.keyTail}'),
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SettingsSection(
              title: l10n.engineProviderBasicInfo,
              children: [
                FormFieldGroup(
                  children: [
                    if (_new)
                      FormFieldBlock(
                        label: l10n.agentApiKeyProvider,
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final preset in channelPresets)
                              CapsuleChoiceChip(
                                label: preset.name,
                                selected: _preset == preset,
                                onSelected: () {
                                  if (!_saving) setState(() => _fill(preset));
                                },
                              ),
                            CapsuleChoiceChip(
                              label: l10n.agentApiKeyCustom,
                              selected: _preset == null,
                              onSelected: () {
                                if (!_saving) setState(() => _fill(null));
                              },
                            ),
                          ],
                        ),
                      ),
                    if (custom) ...[
                      FormFieldBlock(
                        label: l10n.agentEndpointName,
                        child: TextField(
                          controller: _name,
                          enabled: !_saving,
                          autocorrect: false,
                          textInputAction: TextInputAction.next,
                          decoration: InputDecoration(hintText: Uri.tryParse(_url.text.trim())?.host),
                        ),
                      ),
                      FormFieldBlock(
                        label: l10n.agentEndpointProtocol,
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final protocol in channelProtocols)
                              CapsuleChoiceChip(
                                label: channelProtocolLabel(protocol),
                                selected: _protocol == protocol,
                                onSelected: () {
                                  if (_saving) return;
                                  setState(() {
                                    _protocol = protocol;
                                    _settleStaged();
                                  });
                                },
                              ),
                          ],
                        ),
                      ),
                      FormFieldBlock(
                        label: 'Base URL',
                        error: _urlError,
                        helper: _protocol == 'gemini' ? l10n.modelChannelGeminiUrlHint : null,
                        child: TextField(
                          controller: _url,
                          enabled: !_saving,
                          style: mono,
                          autocorrect: false,
                          enableSuggestions: false,
                          keyboardType: TextInputType.url,
                          textInputAction: TextInputAction.next,
                          onChanged: (_) => setState(() {
                            _urlError = null;
                            _settleStaged();
                          }),
                          decoration: InputDecoration(
                            hintText: _protocol == 'anthropic'
                                ? 'https://api.example.com'
                                : 'https://api.example.com/v1',
                            error: _urlError == null ? null : const SizedBox.shrink(),
                          ),
                        ),
                      ),
                    ] else if (!_new)
                      FormFieldBlock(
                        label: l10n.modelChannelAddresses,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 6,
                          children: [
                            for (final entry in _endpoints.entries) ...[
                              Text(
                                channelProtocolLabel(entry.key),
                                style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                              ),
                              Padding(
                                padding: const EdgeInsets.only(bottom: 4),
                                child: Text(
                                  entry.value.isEmpty ? l10n.modelChannelOfficial : entry.value,
                                  style: AppType.monoSmall().copyWith(color: scheme.onSurfaceVariant),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    FormFieldBlock(
                      label: 'API Key',
                      error: _keyError,
                      helper: _new
                          ? l10n.agentApiKeyStaysOnHost
                          : l10n.modelChannelKeyKeep('…${channel!.keyTail ?? ''}'),
                      trailing: FormSmallButton(
                        label: l10n.commonPaste,
                        onPressed: _saving ? null : () => unawaited(_paste()),
                      ),
                      child: TextField(
                        controller: _key,
                        enabled: !_saving,
                        obscureText: _obscure,
                        obscuringCharacter: '•',
                        autocorrect: false,
                        enableSuggestions: false,
                        enableIMEPersonalizedLearning: false,
                        keyboardType: TextInputType.visiblePassword,
                        onChanged: (_) {
                          if (_keyError != null) setState(() => _keyError = null);
                        },
                        decoration: InputDecoration(
                          hintText: 'sk-…',
                          error: _keyError == null ? null : const SizedBox.shrink(),
                          suffixIcon: IconButton(
                            tooltip: _obscure ? l10n.engineFieldShow : l10n.commonHide,
                            icon: Icon(_obscure ? AppIcons.showSecret : AppIcons.hideSecret, size: 20),
                            onPressed: () => setState(() => _obscure = !_obscure),
                          ),
                        ),
                      ),
                    ),
                    // A known service's models are its own business; an address of the
                    // person's own has to be told what it serves.
                    if (custom || _locked)
                      FormFieldBlock(
                        label: l10n.agentEndpointModels,
                        helper: l10n.agentEndpointModelsHint,
                        error: _modelError,
                        child: TextField(
                          controller: _models,
                          enabled: !_saving,
                          style: mono,
                          autocorrect: false,
                          enableSuggestions: false,
                          textInputAction: TextInputAction.done,
                          onChanged: (_) => setState(() {
                            _modelError = null;
                            _settleStaged();
                          }),
                          decoration: InputDecoration(
                            hintText: 'model-a, model-b',
                            error: _modelError == null ? null : const SizedBox.shrink(),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
            _users(context),
            SmoothSize(
              duration: AppMotion.of(context, AppMotion.standard),
              curve: AppMotion.std,
              alignment: Alignment.topCenter,
              child: _error == null
                  ? const SizedBox(width: double.infinity)
                  : Padding(
                      padding: const EdgeInsets.fromLTRB(24, 12, 24, 0),
                      child: Semantics(
                        liveRegion: true,
                        child: Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: colors.danger)),
                      ),
                    ),
            ),
            if (!_new) ...[
              const SizedBox(height: 24),
              ListPageCard(
                children: [
                  ListPageRow(
                    icon: AppIcons.delete,
                    title: l10n.modelChannelRemove,
                    danger: true,
                    chevron: false,
                    onTap: _saving ? null : () => unawaited(_remove()),
                  ),
                ],
              ),
            ],
            const SizedBox(height: FormBottomBar.height),
          ],
        ),
      ],
    );

    return DiscardGuard(
      listenable: _edits,
      isDirty: () => !_saving && _signature() != _clean,
      child: Stack(
        children: [
          page,
          Positioned(
            left: 0,
            right: 0,
            bottom: MediaQuery.viewInsetsOf(context).bottom,
            child: FormBottomBar(
              child: FilledButton(
                onPressed: _saving ? null : _save,
                child: _saving
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2, color: scheme.onPrimary),
                          ),
                          const SizedBox(width: 10),
                          Text(l10n.agentApiKeySaving),
                        ],
                      )
                    : Text(l10n.commonSave),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Who runs on the channel: every agent that could, each with its switch.
  Widget _users(BuildContext context) {
    final l10n = context.l10n;
    final channel = _channel;
    bool fits(String backend) => backend == _dsh || channel == null ? _fits(backend) : channel.fits.contains(backend);
    bool on(String backend) => channel == null
        ? _staged.contains(backend)
        : backend == _dsh
        ? channel.dsh != null
        : channel.uses.contains(backend);

    Widget row(String backend, String label, Widget mark, {String? note, bool enabled = true}) => ListPageRow(
      leading: mark,
      title: label,
      subtitle: note,
      subtitleMaxLines: 2,
      chevron: false,
      trailing: _busy == backend
          ? const AgentRowSpinner()
          : Switch.adaptive(
              value: on(backend),
              onChanged: !enabled || _saving || _busy != null
                  ? null
                  : (value) {
                      if (channel != null) {
                        unawaited(_flip(backend, value));
                      } else {
                        Feel.tick();
                        setState(() => value ? _staged.add(backend) : _staged.remove(backend));
                      }
                    },
            ),
    );

    final rows = [
      for (final target in widget.targets)
        if (fits(target.backend))
          row(
            target.backend,
            target.label,
            AgentMark(id: target.backend, label: target.label),
            note: !target.installed
                ? l10n.agentBackendNotInstalled
                : target.many
                ? null
                : l10n.modelChannelSwitches,
            enabled: target.installed,
          ),
      if (fits(_dsh)) row(_dsh, 'DSH', const AgentMark.dsh(), note: channel == null ? null : l10n.modelChannelDshNote),
    ];
    return Padding(
      padding: const EdgeInsets.only(top: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListPageCard(
            title: l10n.modelChannelUsers,
            children: rows.isEmpty
                ? [ListPageRow(icon: AppIcons.info, title: l10n.modelChannelNoUsers, titleMaxLines: 3)]
                : rows,
          ),
          FeatureNote(l10n.agentApiKeyNewChatsOnly),
        ],
      ),
    );
  }
}

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/sessions_state.dart';
import 'relay_role_io.dart';

/// 「角色导入导出」底部弹层：整体 / 当前会话 两种范围，先预览再确认导入导出。
/// 入口在 [showRelayMemoryAndCardSheet] 里（见 relay_memory_sheet.dart）。
Future<void> showRelayRoleIoSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (_) => const _RelayRoleIoSheet(),
  );
}

Future<bool?> _confirmDialog(BuildContext context,
    {required String title, required String content}) {
  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(child: Text(content, style: const TextStyle(fontSize: 13, height: 1.5))),
      actions: [
        TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
        FilledButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('确认')),
      ],
    ),
  );
}

class _RelayRoleIoSheet extends ConsumerStatefulWidget {
  const _RelayRoleIoSheet();

  @override
  ConsumerState<_RelayRoleIoSheet> createState() => _RelayRoleIoSheetState();
}

class _RelayRoleIoSheetState extends ConsumerState<_RelayRoleIoSheet> {
  String _scope = 'global';
  RelayRoleExportPreview? _preview;
  bool _busy = false;
  String? _tip;

  @override
  void initState() {
    super.initState();
    _refreshPreview();
  }

  String? get _currentSessionId {
    final id = ref.read(currentSessionProvider);
    return (id == null || id.trim().isEmpty) ? null : id;
  }

  Future<void> _refreshPreview() async {
    final sessionId = _currentSessionId;
    try {
      final preview = _scope == 'session' && sessionId != null
          ? await RelayRoleIo.previewSessionExport(sessionId)
          : await RelayRoleIo.previewGlobalExport();
      if (!mounted) return;
      setState(() => _preview = preview);
    } catch (e) {
      if (mounted) setState(() => _tip = e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> _setScope(String scope) async {
    if (scope == 'session' && _currentSessionId == null) {
      setState(() => _tip = '当前没有选中的会话，先在会话列表里打开一个会话。');
      return;
    }
    setState(() {
      _scope = scope;
      _preview = null;
      _tip = null;
    });
    await _refreshPreview();
  }

  Future<void> _export() async {
    final preview = _preview;
    final sessionId = _currentSessionId;
    if (preview == null || _busy) return;
    if (_scope == 'session' && sessionId == null) return;

    final ok = await _confirmDialog(
      context,
      title: '确认导出',
      content: '${preview.text}\n\n确认后生成导出 JSON 并复制到剪贴板。',
    );
    if (ok != true || !mounted) return;

    setState(() {
      _busy = true;
      _tip = null;
    });
    try {
      final raw = _scope == 'session'
          ? await RelayRoleIo.exportSessionRoleJson(sessionId!)
          : await RelayRoleIo.exportGlobalRoleJson();
      await Clipboard.setData(ClipboardData(text: raw));
      if (mounted) setState(() => _tip = '已复制${_scope == 'global' ? '整体' : '当前会话'}导出 JSON 到剪贴板');
    } catch (e) {
      if (mounted) setState(() => _tip = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = clip?.text?.trim() ?? '';
    if (!mounted) return;
    if (raw.isEmpty) {
      setState(() => _tip = '剪贴板是空的，先复制一份角色导出 JSON');
      return;
    }
    final RelayRoleExportDoc doc;
    try {
      doc = RelayRoleIo.parseExportJson(raw);
    } catch (e) {
      setState(() => _tip = e.toString().replaceFirst('Exception: ', ''));
      return;
    }
    if (_scope == 'global' && !doc.isGlobal) {
      setState(() => _tip = '剪贴板里是单独导出文件，请先切到「当前会话」再导入');
      return;
    }
    if (_scope == 'session' && !doc.isSession) {
      setState(() => _tip = '剪贴板里是整体导出文件，请先切到「整体」再导入');
      return;
    }
    final sessionId = _currentSessionId;
    if (_scope == 'session' && sessionId == null) {
      setState(() => _tip = '当前没有选中的会话，先在会话列表里打开一个会话。');
      return;
    }

    final ok = await _confirmDialog(
      context,
      title: '确认导入${_scope == 'global' ? '整体' : '当前会话'}角色',
      content: '人设：${doc.persona.name.isEmpty ? '（未设置）' : doc.persona.name}（${doc.persona.persona.length} 字）\n'
          '置顶记忆 ${doc.memory.pinned.length} 条 · 纪要 ${doc.memory.summary.length} 字\n\n'
          '将覆盖当前${_scope == 'global' ? '全局人设与全局记忆' : '会话单独角色与会话记忆'}。',
    );
    if (ok != true || !mounted) return;

    setState(() {
      _busy = true;
      _tip = null;
    });
    try {
      final result = _scope == 'global'
          ? await RelayRoleIo.importGlobalRoleJson(raw)
          : await RelayRoleIo.importSessionRoleJson(sessionId!, raw);
      await _refreshPreview();
      if (mounted) {
        setState(() => _tip = '已导入${result.scope == 'global' ? '整体' : '当前会话'}角色：'
            '${result.personaName.isEmpty ? '（未设置）' : result.personaName}');
      }
    } catch (e) {
      if (mounted) setState(() => _tip = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _removeSessionOverride() async {
    final sessionId = _currentSessionId;
    if (sessionId == null) return;
    final ok = await _confirmDialog(
      context,
      title: '移除当前会话单独角色',
      content: '移除该会话的单独角色和会话记忆，之后自动回退整体人设。',
    );
    if (ok != true || !mounted) return;
    await RelayRoleIo.removeSessionOverride(sessionId);
    await _refreshPreview();
    if (mounted) setState(() => _tip = '已移除当前会话的单独角色与记忆，回退整体人设');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sessionId = ref.watch(currentSessionProvider);
    final hasSession = sessionId != null && sessionId.trim().isNotEmpty;
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 16, 20, MediaQuery.of(context).viewInsets.bottom + 24),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('角色导入导出', style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            const Text(
              '整体 = 全局人设 + 全局记忆（作用于全部会话）；当前会话 = 只属于这一个会话，优先级更高，移除后回退整体人设。',
              style: TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('整体'),
                  selected: _scope == 'global',
                  onSelected: (_) => _setScope('global'),
                ),
                ChoiceChip(
                  label: const Text('当前会话'),
                  selected: _scope == 'session',
                  onSelected: hasSession ? (_) => _setScope('session') : null,
                ),
              ],
            ),
            if (hasSession)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('当前会话：$sessionId',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11)),
              ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                _preview == null ? '正在生成导出预览...' : _preview!.text,
                style: const TextStyle(fontSize: 12, height: 1.5),
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _busy ? null : _export,
              icon: const Icon(Icons.upload_rounded, size: 18),
              label: Text(_scope == 'global' ? '导出整体并复制 JSON' : '导出当前会话并复制 JSON'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _busy ? null : _import,
              icon: const Icon(Icons.download_rounded, size: 18),
              label: Text('从剪贴板导入${_scope == 'global' ? '整体' : '当前会话'}角色'),
            ),
            if (_scope == 'session' && hasSession) ...[
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: _busy ? null : _removeSessionOverride,
                icon: const Icon(Icons.delete_outline_rounded, size: 18),
                label: const Text('移除当前会话单独角色（回退整体人设）'),
              ),
            ],
            if (_tip != null) ...[
              const SizedBox(height: 10),
              Text(_tip!, style: TextStyle(fontSize: 12, color: theme.colorScheme.primary)),
            ],
          ],
        ),
      ),
    );
  }
}

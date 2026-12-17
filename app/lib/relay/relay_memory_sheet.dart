import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/settings_state.dart';
import '../ui/tavern/tavern_import_files.dart';
import 'relay_role_io_sheet.dart';
import 'relay_service.dart';

Future<void> showRelayMemoryAndCardSheet(BuildContext context, {String recentTranscript = ''}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (_) => _RelayMemorySheet(recentTranscript: recentTranscript),
  );
}

class _RelayMemorySheet extends ConsumerStatefulWidget {
  const _RelayMemorySheet({required this.recentTranscript});

  final String recentTranscript;

  @override
  ConsumerState<_RelayMemorySheet> createState() => _RelayMemorySheetState();
}

class _RelayMemorySheetState extends ConsumerState<_RelayMemorySheet> {
  final _pinInput = TextEditingController();
  final _summaryCtrl = TextEditingController();
  final _backupCtrl = TextEditingController();
  List<String> _pins = const [];
  bool _busy = false;
  String? _tip;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _pinInput.dispose();
    _summaryCtrl.dispose();
    _backupCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final pins = await RelayService.loadPinnedMemories();
    final sum = await RelayService.loadCompressedSummary();
    if (!mounted) return;
    setState(() {
      _pins = pins;
      _summaryCtrl.text = sum;
    });
  }

  Future<void> _addPin() async {
    final text = _pinInput.text.trim();
    if (text.isEmpty) return;
    final next = [..._pins, text];
    await RelayService.savePinnedMemories(next);
    _pinInput.clear();
    if (mounted) setState(() => _pins = next);
  }

  Future<void> _removePin(int index) async {
    final next = [..._pins]..removeAt(index);
    await RelayService.savePinnedMemories(next);
    if (mounted) setState(() => _pins = next);
  }

  Future<void> _compressNow() async {
    final key = ref.read(settingsProvider).apiKey.trim();
    if (key.isEmpty) return;
    final excerpt = widget.recentTranscript.trim().isNotEmpty
        ? widget.recentTranscript.trim()
        : _pins.join('\n');
    if (excerpt.isEmpty) {
      setState(() => _tip = '当前没有需要压缩的新剧情，请先对话或添加置顶记忆。');
      return;
    }
    setState(() {
      _busy = true;
      _tip = null;
    });
    try {
      final result = await RelayService.compressStoryMemory(key, _summaryCtrl.text, excerpt);
      if (!mounted) return;
      setState(() {
        _summaryCtrl.text = result;
        _tip = '已生成最新结构化剧情记忆纪要（原有对话全文依然完整保留）。';
      });
    } catch (e) {
      if (mounted) setState(() => _tip = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 16, 20, MediaQuery.of(context).viewInsets.bottom + 24),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('角色卡导入 · 长期记忆保留与压缩',
                style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: () async {
                final imported = await importTavernFiles(context, ref);
                if (!mounted) return;
                setState(() {
                  _tip = imported == null ? null : '角色卡「${imported.name}」导入成功！';
                });
              },
              icon: const Icon(Icons.person_add_alt_1_rounded),
              label: const Text('一键导入角色卡（PNG V2/V3 / JSON / 世界书）'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () => showRelayRoleIoSheet(context),
              icon: const Icon(Icons.swap_horiz_rounded),
              label: const Text('角色导入导出（整体 / 当前会话）'),
            ),
            const SizedBox(height: 16),
            const Text('L0 永久置顶记忆（永不遗忘的核心人设/关系约定）',
                style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _pinInput,
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: '输入一条永久保留的事实或称呼约定...',
                      border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(12))),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonal(onPressed: _addPin, child: const Text('置顶')),
              ],
            ),
            if (_pins.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (var i = 0; i < _pins.length; i++)
                    InputChip(
                      label: Text(_pins[i], maxLines: 1, overflow: TextOverflow.ellipsis),
                      onDeleted: () => _removePin(i),
                    ),
                ],
              ),
            ],
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text('L1 长期剧情压缩纪要（按需整理，默认高保真不阉割）',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
                TextButton.icon(
                  onPressed: _busy ? null : _compressNow,
                  icon: const Icon(Icons.auto_awesome_rounded, size: 16),
                  label: Text(_busy ? '整理中...' : '一键整理'),
                ),
              ],
            ),
            TextField(
              controller: _summaryCtrl,
              maxLines: 4,
              decoration: const InputDecoration(
                hintText: '可手动编辑或点击右上角“一键整理”自动归纳剧情里程碑...',
                border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(12))),
              ),
              onChanged: (v) => RelayService.saveCompressedSummary(v),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () async {
                      final raw = await RelayService.exportMemoryBackupJson();
                      await Clipboard.setData(ClipboardData(text: raw));
                      if (mounted) setState(() => _tip = '已复制完整记忆备份 JSON 到剪贴板');
                    },
                    icon: const Icon(Icons.upload_rounded, size: 16),
                    label: const Text('复制备份 JSON'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () async {
                      final clip = await Clipboard.getData(Clipboard.kTextPlain);
                      if (clip?.text == null || clip!.text!.trim().isEmpty) return;
                      try {
                        await RelayService.importMemoryBackupJson(clip.text!);
                        await _load();
                        if (mounted) setState(() => _tip = '已从剪贴板恢复全部置顶与压缩记忆');
                      } catch (_) {
                        if (mounted) setState(() => _tip = '剪贴板内容不是有效的记忆备份 JSON');
                      }
                    },
                    icon: const Icon(Icons.download_rounded, size: 16),
                    label: const Text('从剪贴板恢复'),
                  ),
                ),
              ],
            ),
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

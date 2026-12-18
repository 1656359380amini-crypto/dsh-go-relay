import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../tavern/tavern_provider.dart';
import 'relay_local_documents.dart';
import 'relay_role_export.dart';
import 'relay_role_io.dart';
import 'relay_role_management.dart';

const _overallSource = '\u0000overall';

Future<void> showRelayRoleIoSheet(BuildContext context, {String? tavernChatId}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (_) => _RoleSheet(chatId: tavernChatId),
);

Future<bool> _confirm(BuildContext context, String title, String text, String action) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: SelectableText(text)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(action)),
        ],
      ),
    ) ??
    false;

class _RoleSheet extends ConsumerStatefulWidget {
  const _RoleSheet({required this.chatId});
  final String? chatId;

  @override
  ConsumerState<_RoleSheet> createState() => _RoleSheetState();
}

class _RoleSheetState extends ConsumerState<_RoleSheet> {
  static const _limit = 2 * 1024 * 1024;
  late bool _session = widget.chatId != null;
  bool _busy = false;
  String? _tip;
  String? get _target => _session ? widget.chatId : null;
  String get _label => _session ? '当前会话' : '整体';

  Future<void> _run(Future<String?> Function() work) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _tip = null;
    });
    try {
      final tip = await work();
      if (mounted) setState(() => _tip = tip);
    } on FormatException catch (e) {
      if (mounted) setState(() => _tip = e.message);
    } catch (_) {
      if (mounted) setState(() => _tip = '未完成。请检查角色文件或本机保存位置。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() => _run(() async {
    final id = _target;
    final scope = _label;
    final file = await FilePicker.pickFile(type: FileType.custom, allowedExtensions: const ['json']);
    if (!mounted || file == null) return null;
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in file.readAsByteStream()) {
      if (buffer.length + chunk.length > _limit) throw const FormatException('只支持 2 MB 以内的人设 JSON。');
      buffer.add(chunk);
    }
    final doc = RelayRoleIo.parseExportJson(utf8.decode(buffer.takeBytes()));
    final name = doc.persona.name;
    final pins = doc.memory.pinned.length;
    final definition = doc.persona.persona;
    final title = safeRoleLabel(file.name);
    if (!mounted ||
        !await _confirm(
          context,
          '导入到$scope',
          '文件：$title\n人设：$name\n包含 $pins 条记忆摘录。\n\n$definition\n\n将替换这个范围的人设设置；不修改已有消息。',
          '导入',
        )) {
      return null;
    }
    if (!mounted) return null;
    await RelayRoleManagement.apply(chatId: id, filename: file.name, doc: doc);
    return '已保存$scope人设。';
  });

  Future<void> _clear() => _run(() async {
    final id = _target;
    final scope = _label;
    if (!await _confirm(context, '清除$scope人设？', '只清除这个范围的人设，不删除对话、历史记录或已保存的记忆。', '清除人设')) return null;
    if (!mounted) return null;
    await RelayRoleManagement.clearPersona(id);
    return '已清除$scope人设。';
  });

  Future<void> _export(PresentedRelayRole? role) => _run(() async {
    final tavern = ref.read(tavernProvider);
    final chats = await tavern.watchChats().first;
    final global = await RelayRoleIo.loadGlobalPersona();
    if (!mounted) return null;
    final choices = await showDialog<({String name, List<String> ids, bool memory})>(
      context: context,
      builder: (_) => _RoleExportDialog(
        chats: chats,
        selected: _target,
        name: role?.display ?? '',
        hasOverall: global != null && !global.isEmpty,
      ),
    );
    if (!mounted || choices == null) return null;
    final inputs = <RelayRoleExportInput>[];
    final byId = {for (final chat in chats) chat.id: chat};
    for (final id in choices.ids) {
      if (!mounted) return null;
      if (id == _overallSource && global != null && !global.isEmpty) {
        inputs.add(
          RelayRoleExportInput(
            label: global.name,
            definition: global.persona,
            memory: choices.memory ? await RelayRoleIo.loadGlobalMemory() : const RelayRoleMemory(),
          ),
        );
      } else if (byId[id] case final chat?) {
        inputs.add(await collectTavernRole(tavern, chat, includeMemory: choices.memory));
      }
    }
    if (inputs.isEmpty || inputs.first.definition.trim().isEmpty) {
      throw const FormatException('主角色没有可导出的人设，请选另一个主角色。');
    }
    final result = composePortableRole(choices.name, inputs, includeMemory: choices.memory);
    final name = roleDocumentName(result.persona.name);
    final text = result.persona.persona;
    final pins = result.memory.pinned;
    final summary = result.memory.summary;
    final notes = [...pins, summary].join('\n');
    final memory = result.memory.isEmpty ? '不含聊天记忆。' : '将包含以下记忆：\n$notes';
    if (!mounted || !await _confirm(context, '核对要导出的人设', '文件：$name\n\n$text\n\n$memory', '选择保存位置')) return null;
    if (!mounted) return null;
    final bytes = result.encode();
    if (bytes.length > _limit) throw const FormatException('人设 JSON 超过 2 MB。');
    final saved = await ref.read(relayLocalDocumentsProvider).saveRoleDocument(name, bytes);
    return saved ? '人设已保存。' : null;
  });

  @override
  Widget build(BuildContext context) {
    final presentation = ref.watch(presentedRelayRoleProvider(_target)).asData?.value;
    final name = presentation?.display ?? '';
    final definition = presentation?.persona.persona ?? '';
    final scope = switch (presentation?.source) {
      RelayRoleSource.session => '当前会话',
      RelayRoleSource.global => '整体',
      _ => '',
    };
    final ownRole = _session
        ? presentation?.source == RelayRoleSource.session
        : presentation?.source == RelayRoleSource.global;
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 16, 20, MediaQuery.viewInsetsOf(context).bottom + 24),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('酒馆人设', style: Theme.of(context).textTheme.titleLarge),
            const Text('当前会话的人设优先。这里不改变玩家人设、角色卡或历史聊天。'),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('整体'),
                  selected: !_session,
                  onSelected: _busy
                      ? null
                      : (_) => setState(() {
                          _session = false;
                          _tip = null;
                        }),
                ),
                ChoiceChip(
                  label: const Text('当前会话'),
                  selected: _session,
                  onSelected: _busy || widget.chatId == null
                      ? null
                      : (_) => setState(() {
                          _session = true;
                          _tip = null;
                        }),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(scope.isEmpty ? '当前没有生效的人设' : '生效人设：$name · $scope', maxLines: 2, overflow: TextOverflow.ellipsis),
            if (definition.isNotEmpty)
              TextButton(onPressed: () => _confirm(context, '查看生效人设', definition, '关闭'), child: const Text('查看人设正文')),
            FilledButton.icon(
              onPressed: _busy ? null : () => _export(presentation),
              icon: const Icon(Icons.file_download_outlined),
              label: const Text('导出人设 JSON'),
            ),
            OutlinedButton.icon(
              onPressed: _busy ? null : _import,
              icon: const Icon(Icons.file_open_outlined),
              label: const Text('选择 JSON 文件导入'),
            ),
            if (ownRole) TextButton(onPressed: _busy ? null : _clear, child: Text('清除$_label人设')),
            if (_tip case final message?) Semantics(liveRegion: true, child: Text(message)),
          ],
        ),
      ),
    );
  }
}

class _RoleExportDialog extends StatefulWidget {
  const _RoleExportDialog({required this.chats, required this.selected, required this.name, required this.hasOverall});
  final List<TavernChatSummary> chats;
  final String? selected;
  final String name;
  final bool hasOverall;

  @override
  State<_RoleExportDialog> createState() => _RoleExportDialogState();
}

class _RoleExportDialogState extends State<_RoleExportDialog> {
  late final _name = TextEditingController(text: widget.name);
  late final Set<String> _selected = {?widget.selected};
  late bool _global = widget.selected == null && widget.hasOverall;
  late String? _primary = widget.selected ?? (widget.hasOverall ? _overallSource : null);
  bool _memory = false;

  List<String> get _sourceIds => [
    if (_global) _overallSource,
    ...widget.chats.map((c) => c.id).where(_selected.contains),
  ];
  String? get _effectivePrimary => _sourceIds.contains(_primary) ? _primary : _sourceIds.firstOrNull;
  String _sourceLabel(String id) {
    if (id == _overallSource) return '整体人设';
    final title = widget.chats.firstWhere((chat) => chat.id == id).title;
    return title.isEmpty ? '未命名会话' : title;
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('选会话，合成一个人设'),
    content: SizedBox(
      width: 420,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _name,
              maxLength: 64,
              decoration: const InputDecoration(labelText: '人设名称（也用作文件名）'),
              onChanged: (_) => setState(() {}),
            ),
            SwitchListTile(
              title: const Text('包含选中会话的部分聊天记忆'),
              subtitle: const Text('默认不导出。开启后会先给你看要保存的内容。'),
              value: _memory,
              onChanged: (value) => setState(() => _memory = value),
            ),
            CheckboxListTile(
              title: const Text('整体人设'),
              value: _global,
              onChanged: !widget.hasOverall || (!_global && _selected.length >= 20)
                  ? null
                  : (value) => setState(() => _global = value ?? false),
            ),
            for (final chat in widget.chats)
              CheckboxListTile(
                key: ValueKey(chat.id),
                title: Text(chat.title.isEmpty ? '未命名会话' : chat.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                value: _selected.contains(chat.id),
                onChanged: !_selected.contains(chat.id) && _selected.length + (_global ? 1 : 0) >= 20
                    ? null
                    : (value) => setState(() {
                        if (value == true) {
                          _selected.add(chat.id);
                        } else {
                          _selected.remove(chat.id);
                        }
                      }),
              ),
            if (_sourceIds.length > 1)
              InputDecorator(
                decoration: const InputDecoration(labelText: '主角色'),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: _effectivePrimary,
                    items: [
                      for (final id in _sourceIds)
                        DropdownMenuItem(
                          value: id,
                          child: Text(_sourceLabel(id), overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: (value) => setState(() => _primary = value),
                  ),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
      FilledButton(
        onPressed: _name.text.trim().isEmpty || _effectivePrimary == null
            ? null
            : () => Navigator.pop(context, (
                name: _name.text,
                ids: roleExportSourceOrder(_sourceIds, _effectivePrimary),
                memory: _memory,
              )),
        child: const Text('预览导出'),
      ),
    ],
  );
}

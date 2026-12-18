import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../state/sessions_state.dart';
import 'relay_role_io.dart';

Future<void> showRelayRoleIoSheet(BuildContext context) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => const _RelayRoleIoSheet(),
    );

Future<bool?> _confirm(
  BuildContext context, {
  required String title,
  required String content,
}) => showDialog<bool>(
  context: context,
  builder: (ctx) => AlertDialog(
    title: Text(title),
    content: SingleChildScrollView(child: Text(content)),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(ctx).pop(false),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.of(ctx).pop(true),
        child: const Text('确认'),
      ),
    ],
  ),
);

class _RelayRoleIoSheet extends ConsumerStatefulWidget {
  const _RelayRoleIoSheet();

  @override
  ConsumerState<_RelayRoleIoSheet> createState() => _RelayRoleIoSheetState();
}

class _RelayRoleIoSheetState extends ConsumerState<_RelayRoleIoSheet> {
  static const _maxRoleBytes = 2 * 1024 * 1024;
  bool _sessionScope = false;
  bool _busy = false;
  String? _tip;
  RelayRoleExportPreview? _preview;
  int _previewEpoch = 0;

  String? get _session {
    final value = ref.read(currentSessionProvider)?.trim();
    return value?.isNotEmpty == true ? value : null;
  }

  @override
  void initState() {
    super.initState();
    _refreshPreview();
  }

  bool _sameTarget(bool sessionScope, String? session) =>
      mounted &&
      _sessionScope == sessionScope &&
      (!sessionScope || _session == session);

  Future<void> _refreshPreview() async {
    final epoch = ++_previewEpoch;
    final isSession = _sessionScope;
    final id = isSession ? _session : null;
    try {
      final preview = isSession
          ? (id == null ? null : await RelayRoleIo.previewSessionExport(id))
          : await RelayRoleIo.previewGlobalExport();
      if (epoch == _previewEpoch && _sameTarget(isSession, id))
        setState(() => _preview = preview);
    } catch (_) {
      if (epoch == _previewEpoch && _sameTarget(isSession, id)) {
        setState(() => _tip = '暂时无法读取角色预览，请重开此页面。');
      }
    }
  }

  Future<void> _switchScope(bool isSession) async {
    if (_busy || (isSession && _session == null)) return;
    setState(() {
      _sessionScope = isSession;
      _preview = null;
      _tip = null;
    });
    await _refreshPreview();
  }

  Future<void> _run(
    Future<String?> Function(bool sessionScope, String? id) run,
  ) async {
    final isSession = _sessionScope;
    final id = isSession ? _session : null;
    if (_busy || (isSession && id == null)) return;
    setState(() {
      _busy = true;
      _tip = null;
    });
    try {
      final result = await run(isSession, id);
      if (result != null && _sameTarget(isSession, id))
        setState(() => _tip = result);
    } on FormatException catch (e) {
      if (_sameTarget(isSession, id)) setState(() => _tip = e.message);
    } catch (_) {
      if (_sameTarget(isSession, id))
        setState(() => _tip = '角色文件操作未完成，请检查文件或存储权限。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _scopeLabel(bool isSession) => isSession ? '当前会话' : '整体';

  String _snapshotSummary(bool isSession, RelayRoleExportDoc doc) =>
      '范围：${_scopeLabel(isSession)}\n人设：${doc.persona.name.isEmpty ? '未设置' : doc.persona.name}\n'
      '人设正文 ${doc.persona.persona.length} 字 · 记忆 ${doc.memory.pinned.length} 条 · 纪要 ${doc.memory.summary.length} 字';

  Future<void> _export() => _run((isSession, id) async {
    // Preview and share the same immutable bytes, never another session's data.
    final raw = isSession
        ? await RelayRoleIo.exportSessionRoleJson(id!)
        : await RelayRoleIo.exportGlobalRoleJson();
    final doc = RelayRoleIo.parseExportJson(raw);
    if (!mounted || !_sameTarget(isSession, id)) return null;
    final accepted = await _confirm(
      context,
      title: '导出${_scopeLabel(isSession)}角色',
      content:
          '${_snapshotSummary(isSession, doc)}\n\n'
          '不会导出账号、密钥或余额字段。人设和记忆正文将保留，请确认其中没有自己粘贴的隐私。'
          '下一步由你自己选择保存或共享位置。',
    );
    if (!mounted || accepted != true || !_sameTarget(isSession, id))
      return null;
    final bytes = Uint8List.fromList(utf8.encode(raw));
    if (bytes.length > _maxRoleBytes)
      throw const FormatException('角色文件超过 2 MB，暂不能导出。');
    final file = isSession
        ? 'relay-session-role.json'
        : 'relay-global-role.json';
    final box = context.findRenderObject() as RenderBox?;
    final result = await SharePlus.instance.share(
      ShareParams(
        files: [
          XFile.fromData(bytes, mimeType: 'application/json', name: file),
        ],
        fileNameOverrides: [file],
        sharePositionOrigin: box == null
            ? null
            : box.localToGlobal(Offset.zero) & box.size,
      ),
    );
    return result.status == ShareResultStatus.dismissed ? null : '已交给系统保存或分享。';
  });

  Future<void> _import() => _run((isSession, id) async {
    final picker = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['json'],
    );
    if (picker == null || !_sameTarget(isSession, id)) return null;
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in picker.readAsByteStream()) {
      if (bytes.length + chunk.length > _maxRoleBytes)
        throw const FormatException('只支持 2 MB 以内的角色备份。');
      bytes.add(chunk);
    }
    final raw = utf8.decode(bytes.takeBytes());
    final doc = RelayRoleIo.parseExportJson(raw);
    final expected = isSession ? doc.isSession : doc.isGlobal;
    if (!expected)
      throw FormatException(
        '文件范围与当前选择不一致。请切到「${doc.isSession ? '当前会话' : '整体'}」再导入。',
      );
    if (!mounted || !_sameTarget(isSession, id)) return null;
    final accepted = await _confirm(
      context,
      title: '导入${_scopeLabel(isSession)}角色',
      content: '${_snapshotSummary(isSession, doc)}\n\n覆盖这个范围的角色和记忆，其余会话不受影响。',
    );
    if (accepted != true || !_sameTarget(isSession, id)) return null;
    if (isSession) {
      await RelayRoleIo.importSessionRoleJson(id!, raw);
    } else {
      await RelayRoleIo.importGlobalRoleJson(raw);
    }
    await _refreshPreview();
    return '已保存${_scopeLabel(isSession)}角色和记忆。';
  });

  Future<void> _remove() => _run((isSession, id) async {
    if (!isSession || id == null) return null;
    final accepted = await _confirm(
      context,
      title: '移除当前会话角色',
      content: '只移除这一个会话的单独角色和记忆，保留整体备份。',
    );
    if (accepted != true || !_sameTarget(isSession, id)) return null;
    await RelayRoleIo.removeSessionOverride(id);
    await _refreshPreview();
    return '已移除当前会话的单独角色和记忆。';
  });

  @override
  Widget build(BuildContext context) {
    final hasSession =
        ref.watch(currentSessionProvider)?.trim().isNotEmpty == true;
    ref.listen(currentSessionProvider, (_, _) {
      if (!_sessionScope) return;
      setState(() {
        _preview = null;
        _tip = null;
      });
      _refreshPreview();
    });
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        20,
        16,
        20,
        MediaQuery.of(context).viewInsets.bottom + 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('角色备份', style: theme.textTheme.titleLarge),
            const SizedBox(height: 6),
            const Text('整体备份和当前会话备份各自独立。先检查范围，再导入或导出 JSON。'),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('整体'),
                  selected: !_sessionScope,
                  onSelected: _busy ? null : (_) => _switchScope(false),
                ),
                ChoiceChip(
                  label: const Text('当前会话'),
                  selected: _sessionScope,
                  onSelected: !hasSession || _busy
                      ? null
                      : (_) => _switchScope(true),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Text(
                  _preview?.text ??
                      (_sessionScope && !hasSession
                          ? '请先打开一个本地会话。'
                          : '暂未读取导出预览。'),
                ),
              ),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: _busy || _preview == null ? null : _export,
              icon: const Icon(Icons.ios_share_rounded),
              label: const Text('导出 JSON 文件'),
            ),
            OutlinedButton.icon(
              onPressed: _busy || (_sessionScope && !hasSession)
                  ? null
                  : _import,
              icon: const Icon(Icons.file_open_outlined),
              label: const Text('选择 JSON 文件导入'),
            ),
            if (_sessionScope && hasSession)
              TextButton(
                onPressed: _busy ? null : _remove,
                child: const Text('移除当前会话备份'),
              ),
            if (_tip != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Semantics(liveRegion: true, child: Text(_tip!)),
              ),
          ],
        ),
      ),
    );
  }
}

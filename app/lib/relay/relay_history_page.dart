import 'dart:async';
import 'dart:io' show Platform;

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'relay_history.dart';
import 'relay_local_documents.dart';

/// Mount only inside the authenticated shell. Skipping does not lose data.
class RelayHistoryStartup extends ConsumerStatefulWidget {
  const RelayHistoryStartup({super.key, required this.child});
  final Widget child;

  @override
  ConsumerState<RelayHistoryStartup> createState() => _RelayHistoryStartupState();
}

class _RelayHistoryStartupState extends ConsumerState<RelayHistoryStartup> {
  AppLifecycleListener? _lifecycle;
  RelayHistoryCoordinator? _service;
  bool _noticeOpen = false;

  @override
  void initState() {
    super.initState();
    if (!Platform.isAndroid) return;
    _lifecycle = AppLifecycleListener(onResume: () => unawaited(_inspect()));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_inspect());
    });
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    _service?.folder.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final service = _service;
    if (service == null || service.folder.value == RelayFolderStatus.ready) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_notice(service));
    });
  }

  Future<void> _inspect() async {
    if (!mounted) return;
    final service = ref.read(relayHistoryProvider);
    if (_service != service) {
      _service?.folder.removeListener(_changed);
      _service = service;
      service.folder.addListener(_changed);
    }
    await service.refresh();
    if (mounted) await _notice(service);
  }

  Future<void> _notice(RelayHistoryCoordinator service) async {
    if (_noticeOpen) return;
    _noticeOpen = true;
    try {
      final notify = await service.claimMissingNotice();
      if (!mounted || !notify) return;
      final lost = service.folder.value == RelayFolderStatus.lost;
      final select = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(lost ? '本地备份目录需要重新授权' : '选择一个酒馆会话备份文件夹'),
          content: const Text('酒馆记录可另存到手机文件，不经过服务器。重装后选择原来的文件夹即可找回。不选也能继续，之后可从设置授权。'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('稍后')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('选择文件夹')),
          ],
        ),
      );
      if (mounted && select == true) {
        final chosen = await service.choose();
        if (!mounted) return;
        final error = service.error.value;
        if (!chosen && error != null) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(error)));
      }
    } finally {
      _noticeOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (Platform.isAndroid) ref.watch(relayHistoryProvider);
    return widget.child;
  }
}

class RelayHistoryPage extends ConsumerStatefulWidget {
  const RelayHistoryPage({super.key});

  static Route<void> route() => MaterialPageRoute<void>(builder: (_) => const RelayHistoryPage());

  @override
  ConsumerState<RelayHistoryPage> createState() => _RelayHistoryPageState();
}

class _RelayHistoryPageState extends ConsumerState<RelayHistoryPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(ref.read(relayHistoryProvider).refresh());
    });
  }

  Future<void> _apply(RelayHistoryCoordinator service, TavernHistoryArchive candidate) async {
    final preview = await service.preview(candidate);
    if (!mounted || preview == null) return;
    final chats = candidate.chats.length, messages = candidate.messageCount;
    final added = preview.added, copies = preview.conflicts, duplicates = preview.duplicates;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('导入酒馆历史'),
        content: Text(
          '文件包含 $chats 个会话、$messages 条可见消息。\n'
          '新增 $added 个，重复跳过 $duplicates 个，冲突保留独立副本 $copies 个。\n'
          '不会覆盖已有会话，也不会恢复角色脚本或运行记录。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(
            onPressed: added + copies == 0 ? null : () => Navigator.pop(context, true),
            child: const Text('合并'),
          ),
        ],
      ),
    );
    if (!mounted || confirm != true) return;
    final result = await service.apply(candidate);
    if (!mounted || result == null) return;
    final total = result.added + result.conflicts, skipped = result.duplicates;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('已导入 $total 个，跳过 $skipped 个重复会话。')));
  }

  @override
  Widget build(BuildContext context) {
    final service = ref.watch(relayHistoryProvider);
    return Scaffold(
      appBar: AppBar(title: const Text('酒馆会话备份')),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: Listenable.merge([service.folder, service.busy, service.scan, service.error]),
          builder: (context, _) {
            final ready = service.folder.value == RelayFolderStatus.ready;
            final busy = service.busy.value;
            final scan = service.scan.value;
            final restored = scan.restored, unreadable = scan.unreadable;
            return ListView(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 28),
              children: [
                const Text('这里只备份酒馆会话，不包括普通 DSH 助手。文件为可读的本地 JSON，请放在自己控制的手机文件夹。'),
                const SizedBox(height: 12),
                Text(switch (service.folder.value) {
                  RelayFolderStatus.checking => '正在检查备份文件夹…',
                  RelayFolderStatus.ready => '本地目录已授权。会话有变化时会自动写入新版本，不删除旧备份。',
                  RelayFolderStatus.lost => '目录无法读取。请重新选择之前的本地文件夹。',
                  RelayFolderStatus.missing => '尚未选择备份文件夹；酒馆仍可正常使用。',
                }),
                const SizedBox(height: 12),
                FilledButton.icon(
                  onPressed: busy || service.folder.value == RelayFolderStatus.checking
                      ? null
                      : () => unawaited(service.choose()),
                  icon: const Icon(Icons.folder_open_outlined),
                  label: Text(ready ? '更换文件夹' : '选择文件夹'),
                ),
                OutlinedButton(
                  onPressed: busy || !ready
                      ? null
                      : () async {
                          final saved = await service.save();
                          if (!context.mounted || service.error.value != null) return;
                          ScaffoldMessenger.of(context)
                              .showSnackBar(SnackBar(content: Text(saved ? '酒馆会话已备份到本机。' : '没有需要新增备份的会话。')));
                        },
                  child: const Text('立即备份全部酒馆会话'),
                ),
                OutlinedButton(
                  onPressed: busy || scan.latest == null ? null : () => unawaited(_apply(service, scan.latest!)),
                  child: const Text('查看并恢复最新备份'),
                ),
                OutlinedButton(
                  onPressed: busy
                      ? null
                      : () async {
                          final candidate = await service.pickArchive();
                          if (context.mounted && candidate != null) await _apply(service, candidate);
                        },
                  child: const Text('从手机选择历史备份'),
                ),
                if (scan.needsReview) const Text('目录中有尚未导入的会话。查看合并预览，或手动保存当前记录；不会删除旧备份。'),
                if (restored > 0) Text('已从所选文件夹找回 $restored 个会话。'),
                if (unreadable > 0) Text('已跳过 $unreadable 份损坏的备份，原文件没有删除。'),
                if (service.error.value case final error?) Semantics(liveRegion: true, child: Text(error)),
                if (busy) const LinearProgressIndicator(),
                const SizedBox(height: 12),
                const Text('包含可见对话正文和分支；不包含密钥、工具调用、隐藏提示或角色卡脚本。'),
              ],
            );
          },
        ),
      ),
    );
  }
}

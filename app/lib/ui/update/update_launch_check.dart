import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../relay/relay_service.dart';
import '../../state/settings_state.dart';

/// Mounted once in the home shell; replaces upstream GitHub update check with
/// our relay station targeted/all-users mandatory force-update modal.
class UpdateLaunchCheck extends ConsumerStatefulWidget {
  const UpdateLaunchCheck({super.key, this.delay = const Duration(seconds: 2)});

  final Duration delay;

  @override
  ConsumerState<UpdateLaunchCheck> createState() => _UpdateLaunchCheckState();
}

class _UpdateLaunchCheckState extends ConsumerState<UpdateLaunchCheck> {
  Timer? _timer;
  AppLifecycleListener? _lifecycle;
  bool _showing = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer(widget.delay, () => unawaited(_check()));
    _lifecycle = AppLifecycleListener(onResume: () => unawaited(_check()));
  }

  @override
  void dispose() {
    _timer?.cancel();
    _lifecycle?.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    if (!mounted || _showing) return;
    final key = ref.read(settingsProvider).apiKey.trim();
    if (key.isEmpty) return;
    final info = await RelayService.checkForcedUpdate(key);
    if (!mounted || _showing || info == null || !info.hasUpdate || info.downloadUrl.isEmpty) return;
    _showing = true;
    await showDialog<void>(
      context: context,
      barrierDismissible: !info.forceUpdate,
      builder: (ctx) => PopScope(
        canPop: !info.forceUpdate,
        child: AlertDialog(
          title: Row(
            children: [
              const Icon(Icons.system_update_rounded),
              const SizedBox(width: 8),
              Expanded(child: Text('发现新版本 v${info.latestVersion}')),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                info.changelog.isNotEmpty
                    ? info.changelog
                    : '请立即下载并覆盖安装最新版本，原有聊天记录与角色卡将完整保留。',
                style: const TextStyle(fontSize: 13, height: 1.5),
              ),
              const SizedBox(height: 10),
              const Text(
                '提示：采用同签名覆盖升级，安装后直接替换旧版，不会出现双应用图标。',
                style: TextStyle(fontSize: 11, color: Colors.grey),
              ),
            ],
          ),
          actions: [
            if (!info.forceUpdate)
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(),
                child: const Text('稍后再说'),
              ),
            FilledButton.icon(
              onPressed: () => launchUrl(Uri.parse(info.downloadUrl), mode: LaunchMode.externalApplication),
              icon: const Icon(Icons.download_rounded, size: 18),
              label: const Text('立即下载覆盖更新'),
            ),
          ],
        ),
      ),
    );
    _showing = false;
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

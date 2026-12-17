import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../relay/relay_force_update.dart';
import '../../relay/relay_service.dart';
import '../../state/settings_state.dart';
import '../../update/installer.dart';

/// Mounted once in the home shell; replaces upstream GitHub update check with
/// our relay station targeted/all-users update prompt. The download, SHA-256
/// check and install all happen inside the app (see relay_force_update.dart).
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

  Future<String?> _abi() async {
    try {
      return (await const ChannelUpdateInstaller().installedApp()).androidAbi;
    } catch (_) {
      return null;
    }
  }

  Future<void> _check() async {
    if (!mounted || _showing) return;
    final key = ref.read(settingsProvider).apiKey.trim();
    if (key.isEmpty) return;
    final info = await RelayService.checkForcedUpdate(key, abi: await _abi());
    if (!mounted || _showing || info == null || !info.hasUpdate || info.downloadUrl.isEmpty) return;
    _showing = true;
    try {
      await showRelayUpdateDialog(context, info);
    } finally {
      _showing = false;
    }
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

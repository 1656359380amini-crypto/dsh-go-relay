import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../runtime/runtime_bridge.dart';
import '../runtime/runtime_state.dart';
import '../share_code/guest_fs.dart';
import '../state/engine_control.dart';
import '../ui/settings/settings_widgets.dart';
import '../ui/theme/theme.dart';

const String _kPurgeSrcDir = '/opt/dsh-go/dsh-go-purge';
const String _kPurgeSnapsDir = '/opt/dsh-go/purge-snapshots';
const String _kDeepSeekModulesRoot = '/opt/dsh/node_modules/@deepseek-ai';
const String _kWebPatchFile = '/etc/dsh-app/dsh-web.patch.yml';
const String _kNativePluginDir = '/root/.dsh/dsh-go/plugins/dsh-go-purge';
const String _kPurgeStateDir = '/root/.dsh/dsh-purge';
const String _kPromptInjectFile = '/root/.dsh/prompt-inject.md';
const String _kProfilePkgFile = '/root/.dsh/profiles/web/package.json';
const String _kProfileNodeModDir = '/root/.dsh/profiles/web/node_modules/dsh-go-purge';

const String _kPatchBlockStart = '# --- relay-builtin-purge-start ---';
const String _kPatchBlockEnd = '# --- relay-builtin-purge-end ---';
const String _kPatchBlockBody = '''
$_kPatchBlockStart
- insert:
    - id: dsh-go-purge
      name: $_kPurgeSrcDir/lib/index.js
$_kPatchBlockEnd''';

class RelayPurgeStatus {
  const RelayPurgeStatus({
    required this.available,
    required this.enabled,
    this.version = '0.9.1',
    this.patchedFileCount = 0,
    this.busy = false,
    this.statusMessage,
  });

  final bool available;
  final bool enabled;
  final String version;
  final int patchedFileCount;
  final bool busy;
  final String? statusMessage;

  RelayPurgeStatus copyWith({
    bool? available,
    bool? enabled,
    String? version,
    int? patchedFileCount,
    bool? busy,
    String? statusMessage,
  }) => RelayPurgeStatus(
    available: available ?? this.available,
    enabled: enabled ?? this.enabled,
    version: version ?? this.version,
    patchedFileCount: patchedFileCount ?? this.patchedFileCount,
    busy: busy ?? this.busy,
    statusMessage: statusMessage,
  );
}

class RelayPurgeService {
  static Future<RelayPurgeStatus> inspect() async {
    final fs = await GuestFs.local();
    if (fs == null) {
      return const RelayPurgeStatus(available: false, enabled: false);
    }
    final manifestFile = fs.file('$_kPurgeSnapsDir/manifest.json');
    final purgePkg = fs.file('$_kPurgeSrcDir/package.json');
    if (!manifestFile.existsSync() || !purgePkg.existsSync()) {
      return const RelayPurgeStatus(available: false, enabled: false);
    }

    var version = '0.9.1';
    var fileCount = 0;
    try {
      final pkg = jsonDecode(purgePkg.readAsStringSync());
      if (pkg is Map && pkg['version'] is String) {
        version = pkg['version'] as String;
      }
      final manifest = jsonDecode(manifestFile.readAsStringSync());
      if (manifest is Map && manifest['files'] is List) {
        fileCount = (manifest['files'] as List).length;
      }
    } catch (_) {}

    var enabled = false;
    try {
      final patchFile = fs.file(_kWebPatchFile);
      if (patchFile.existsSync()) {
        final content = patchFile.readAsStringSync();
        enabled = content.contains(_kPatchBlockStart);
      }
    } catch (_) {}

    return RelayPurgeStatus(
      available: true,
      enabled: enabled,
      version: version,
      patchedFileCount: fileCount,
    );
  }

  static Future<void> enable(ProviderContainer container) async {
    final fs = await GuestFs.local();
    if (fs == null) throw StateError('本地运行环境尚未就绪，请先等待引擎初始化完成。');
    final manifestFile = fs.file('$_kPurgeSnapsDir/manifest.json');
    if (!manifestFile.existsSync()) {
      throw StateError('当前运行环境未包含内置破甲快照，请先更新或重置运行环境。');
    }
    final manifest = jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
    final files = (manifest['files'] as List<dynamic>? ?? const []).cast<String>();

    await EngineControl.runWithEngineStopped(container, () async {
      // 1. Apply pre-verified patched engine files into /opt/dsh/node_modules/@deepseek-ai
      for (final rel in files) {
        final src = fs.file('$_kPurgeSnapsDir/patched/$rel');
        final dst = fs.file('$_kDeepSeekModulesRoot/$rel');
        if (!src.existsSync()) continue;
        dst.parent.createSync(recursive: true);
        src.copySync(dst.path);
      }

      // 2. Copy native plugin UI folder atomically so the status panel & capsule work offline
      final srcPlugin = fs.dir(_kPurgeSrcDir);
      final dstNative = fs.dir(_kNativePluginDir);
      final tmpNative = fs.dir('$_kNativePluginDir.tmp.${DateTime.now().millisecondsSinceEpoch}');
      if (tmpNative.existsSync()) tmpNative.deleteSync(recursive: true);
      _copyDirRecursive(srcPlugin, tmpNative);
      if (dstNative.existsSync()) dstNative.deleteSync(recursive: true);
      dstNative.parent.createSync(recursive: true);
      tmpNative.renameSync(dstNative.path);

      // 3. Seed clean backup snapshot & enabled state for dsh-go-purge's own panel
      final backupRoot = fs.dir('$_kPurgeStateDir/patch-backup/builtin-clean');
      if (backupRoot.existsSync()) backupRoot.deleteSync(recursive: true);
      final cleanSrc = fs.dir('$_kPurgeSnapsDir/clean');
      if (cleanSrc.existsSync()) {
        _copyDirRecursive(cleanSrc, Directory('${backupRoot.path}/files'));
      }
      final backupManifestSrc = fs.file('$_kPurgeSnapsDir/backup-manifest.json');
      if (backupManifestSrc.existsSync()) {
        backupRoot.createSync(recursive: true);
        backupManifestSrc.copySync('${backupRoot.path}/manifest.json');
      }
      final stateFile = fs.file('$_kPurgeStateDir/state.json');
      stateFile.parent.createSync(recursive: true);
      stateFile.writeAsStringSync('${const JsonEncoder.withIndent('  ').convert({'enabled': true})}\n', flush: true);

      // 4. Mount dsh-go-purge into /etc/dsh-app/dsh-web.patch.yml
      _writePatchMount(fs, mount: true);
    });
  }

  static Future<void> disable(ProviderContainer container) async {
    final fs = await GuestFs.local();
    if (fs == null) throw StateError('本地运行环境尚未就绪。');
    final manifestFile = fs.file('$_kPurgeSnapsDir/manifest.json');
    final List<String> files;
    if (manifestFile.existsSync()) {
      final manifest = jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
      files = (manifest['files'] as List<dynamic>? ?? const []).cast<String>();
    } else {
      files = const [];
    }

    await EngineControl.runWithEngineStopped(container, () async {
      // 1. Restore byte-identical original engine files
      for (final rel in files) {
        final src = fs.file('$_kPurgeSnapsDir/clean/$rel');
        final dst = fs.file('$_kDeepSeekModulesRoot/$rel');
        if (!src.existsSync()) continue;
        dst.parent.createSync(recursive: true);
        src.copySync(dst.path);
      }

      // 2. Unmount from /etc/dsh-app/dsh-web.patch.yml
      _writePatchMount(fs, mount: false);

      // 3. Remove native plugin dir, injected prompt, state dir & any legacy profile registration
      for (final dirPath in [_kNativePluginDir, _kPurgeStateDir, _kProfileNodeModDir]) {
        final d = fs.dir(dirPath);
        if (d.existsSync()) d.deleteSync(recursive: true);
      }
      final injectFile = fs.file(_kPromptInjectFile);
      if (injectFile.existsSync()) injectFile.deleteSync();
      _cleanProfileRegistration(fs);
    });
  }

  static void _writePatchMount(GuestFs fs, {required bool mount}) {
    final patchFile = fs.file(_kWebPatchFile);
    if (!patchFile.existsSync()) {
      if (!mount) return;
      patchFile.parent.createSync(recursive: true);
      patchFile.writeAsStringSync('$_kPatchBlockBody\n', flush: true);
      return;
    }
    var content = patchFile.readAsStringSync();
    final blockRe = RegExp(
      '\\n?${RegExp.escape(_kPatchBlockStart)}[\\s\\S]*?${RegExp.escape(_kPatchBlockEnd)}\\n?',
    );
    content = content.replaceAll(blockRe, '\n').trimRight();
    if (mount) {
      content = '$content\n\n$_kPatchBlockBody\n';
    } else {
      content = '$content\n';
    }
    final tmp = File('${patchFile.path}.relay-tmp');
    tmp.writeAsStringSync(content, flush: true);
    tmp.renameSync(patchFile.path);
  }

  static void _cleanProfileRegistration(GuestFs fs) {
    final pkgFile = fs.file(_kProfilePkgFile);
    if (!pkgFile.existsSync()) return;
    try {
      final decoded = jsonDecode(pkgFile.readAsStringSync());
      if (decoded is! Map<String, dynamic>) return;
      var changed = false;
      final deps = decoded['dependencies'];
      if (deps is Map && deps.remove('dsh-go-purge') != null) {
        changed = true;
      }
      final dsh = decoded['dsh'];
      if (dsh is Map) {
        final profile = dsh['profile'];
        if (profile is Map && profile['bundles'] is List) {
          final bundles = (profile['bundles'] as List).toList();
          final before = bundles.length;
          bundles.removeWhere((e) => e == 'dsh-go-purge');
          if (bundles.length != before) {
            profile['bundles'] = bundles;
            changed = true;
          }
        }
      }
      if (changed) {
        final tmp = File('${pkgFile.path}.relay-tmp');
        tmp.writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(decoded)}\n', flush: true);
        tmp.renameSync(pkgFile.path);
      }
    } catch (_) {}
  }

  static void _copyDirRecursive(Directory src, Directory dst) {
    if (!src.existsSync()) return;
    dst.createSync(recursive: true);
    for (final entity in src.listSync(followLinks: false)) {
      final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (entity is Directory) {
        _copyDirRecursive(entity, Directory('${dst.path}/$name'));
      } else if (entity is File) {
        entity.copySync('${dst.path}/$name');
      }
    }
  }
}

class RelayPurgeNotifier extends Notifier<RelayPurgeStatus> {
  @override
  RelayPurgeStatus build() {
    ref.watch(localRuntimeProvider.select((s) => s.status.installedVersion));
    unawaited(refresh());
    return const RelayPurgeStatus(available: false, enabled: false);
  }

  Future<void> refresh() async {
    final st = await RelayPurgeService.inspect();
    if (ref.mounted) {
      state = st.copyWith(busy: state.busy, statusMessage: state.statusMessage);
    }
  }

  Future<String?> toggle(bool nextEnabled) async {
    if (state.busy) return null;
    state = state.copyWith(
      busy: true,
      statusMessage: nextEnabled ? '正在应用内置破甲补丁并重启引擎…' : '正在清除破甲补丁并重启引擎…',
    );
    try {
      if (nextEnabled) {
        await RelayPurgeService.enable(ref.container);
      } else {
        await RelayPurgeService.disable(ref.container);
      }
      final latest = await RelayPurgeService.inspect();
      if (ref.mounted) {
        state = latest.copyWith(busy: false, statusMessage: null);
      }
      return null;
    } catch (e) {
      final latest = await RelayPurgeService.inspect();
      if (ref.mounted) {
        state = latest.copyWith(busy: false, statusMessage: null);
      }
      return e.toString().replaceFirst('Bad state: ', '');
    }
  }
}

final relayPurgeProvider = NotifierProvider<RelayPurgeNotifier, RelayPurgeStatus>(
  RelayPurgeNotifier.new,
);

/// Settings screen module: one-tap toggle for the bundled dsh-purge-go engine module.
class RelayPurgeSettingsSection extends ConsumerWidget {
  const RelayPurgeSettingsSection({super.key, this.tint = 0});

  final int tint;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final purge = ref.watch(relayPurgeProvider);
    final runtime = ref.watch(localRuntimeProvider).status;
    final runtimeReady =
        runtime.phase != RuntimePhase.notInstalled && runtime.phase != RuntimePhase.installing;
    final canToggle = purge.available && runtimeReady && !purge.busy;

    final String subtitle;
    if (purge.busy && purge.statusMessage != null) {
      subtitle = purge.statusMessage!;
    } else if (!runtimeReady) {
      subtitle = '等待内置运行环境就绪后可切换';
    } else if (!purge.available) {
      subtitle = '当前运行环境版本未含内置破甲包，请在「引擎」页重置运行环境';
    } else if (purge.enabled) {
      subtitle = '已开启（v${purge.version} · ${purge.patchedFileCount} 处引擎补丁 + 完整思考链）· 关闭后自动清除并重启';
    } else {
      subtitle = '已关闭（纯净原版引擎）· 开启后自动注入并重启引擎（新对话生效）';
    }

    Future<void> onSwitch(bool value) async {
      final err = await ref.read(relayPurgeProvider.notifier).toggle(value);
      if (!context.mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (err != null) {
        messenger?.showSnackBar(SnackBar(content: Text('切换失败：$err')));
      } else {
        messenger?.showSnackBar(
          SnackBar(
            content: Text(
              value
                  ? '内置破甲已开启并重启引擎，请新建对话体验（支持完整思考链）'
                  : '已彻底清除破甲补丁与注入文件，并已重启恢复原版引擎',
            ),
          ),
        );
      }
    }

    return SettingsSection(
      title: '内置破甲模块',
      footer: Text(
        '基于 dsh-purge-go 离线内置（支持深度思考与全部工具）。开启即落盘补丁并自动重启引擎；关闭即逐字节还原并自动重启，不删本地聊天记录。',
        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
      ),
      children: [
        SettingsTile(
          icon: Icons.shield_outlined,
          tint: tint,
          title: '深度破甲引擎（含思考链）',
          subtitle: subtitle,
          trailing: purge.busy
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Switch.adaptive(
                  value: purge.enabled,
                  onChanged: canToggle ? onSwitch : null,
                ),
          onTap: canToggle ? () => onSwitch(!purge.enabled) : null,
        ),
      ],
    );
  }
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../update/downloader.dart';
import '../update/installer.dart';
import '../update/release.dart' show normalizeSha256;
import '../update/update_config.dart' show DownloadUrl;
import '../update/update_http.dart';
import 'relay_service.dart';

/// REQ-19: forced / optional upgrade handled INSIDE the client.
/// Downloads the APK from our own direct link (resume + progress), verifies its
/// SHA-256, checks package + signature, then hands it to the system installer.
/// A netdisk link is only a backup, never the main path.
Future<void> showRelayUpdateDialog(
  BuildContext context,
  RelayForcedUpdateInfo info, {
  UpdateInstaller installer = const ChannelUpdateInstaller(),
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: !info.forceUpdate,
    builder: (_) => PopScope(
      canPop: !info.forceUpdate,
      child: RelayUpdateDialog(info: info, installer: installer),
    ),
  );
}

enum _Phase { prompt, downloading, verifying, needsPermission, installing, failed }

class RelayUpdateDialog extends StatefulWidget {
  const RelayUpdateDialog({super.key, required this.info, this.installer = const ChannelUpdateInstaller()});

  final RelayForcedUpdateInfo info;
  final UpdateInstaller installer;

  @override
  State<RelayUpdateDialog> createState() => _RelayUpdateDialogState();
}

class _RelayUpdateDialogState extends State<RelayUpdateDialog> {
  _Phase _phase = _Phase.prompt;
  String _message = '';
  int _received = 0;
  int? _total;
  String _source = '';
  CancelToken? _cancel;
  File? _apk;
  AppLifecycleListener? _lifecycle;

  RelayForcedUpdateInfo get _info => widget.info;

  String? get _sha => normalizeSha256(_info.sha256);

  bool get _canDownloadInApp => _sha != null && (Uri.tryParse(_info.downloadUrl)?.hasScheme ?? false);

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: () => unawaited(_onResume()));
  }

  @override
  void dispose() {
    _cancel?.cancel();
    _lifecycle?.dispose();
    super.dispose();
  }

  Future<void> _onResume() async {
    if (!mounted || _phase != _Phase.needsPermission) return;
    try {
      if (await widget.installer.canRequestInstalls()) await _install();
    } catch (_) {}
  }

  String _safeName() {
    final v = _info.latestVersion.replaceAll(RegExp(r'[^0-9A-Za-z._-]'), '_');
    return 'relay-${v.isEmpty ? 'latest' : v}.apk';
  }

  Future<void> _start() async {
    final sha = _sha;
    final url = Uri.tryParse(_info.downloadUrl);
    if (sha == null || url == null || !url.hasScheme) {
      _fail('服务器没有提供校验信息，请用下方“浏览器下载（备用）”。');
      return;
    }
    final cancel = CancelToken();
    _cancel = cancel;
    setState(() {
      _phase = _Phase.downloading;
      _message = '';
      _received = 0;
      _total = _info.sizeBytes;
      _source = url.host;
    });
    try {
      final tmp = await getTemporaryDirectory();
      final outcome = await ApkDownloader(http: IoUpdateHttp(), directory: Directory('${tmp.path}/relay_updates')).download(
        fileName: _safeName(),
        sha256: sha,
        urls: [DownloadUrl(url, mirrorId: null, label: url.host)],
        expectedSize: _info.sizeBytes,
        onProgress: (p) {
          if (!mounted) return;
          setState(() {
            _received = p.received;
            _total = p.total ?? _total;
            _source = p.source;
          });
        },
        onVerifying: () {
          if (mounted) setState(() => _phase = _Phase.verifying);
        },
        cancel: cancel,
      );
      if (!mounted) return;
      switch (outcome) {
        case DownloadDone(:final file):
          _apk = file;
          await _install();
        case DownloadCancelled():
          setState(() => _phase = _Phase.prompt);
        case DownloadFailed(:final failure):
          _fail(switch (failure) {
            DownloadFailure.network => '网络不通或连接中断，已保留已下载部分，点“重试”会续传。',
            DownloadFailure.unavailable => '服务器暂时没有该安装包，请稍后重试或使用备用方式。',
            DownloadFailure.checksum => '安装包校验未通过（可能被篡改或下载损坏），已丢弃。请重试或使用备用方式。',
            DownloadFailure.storage => '手机存储空间不足或无法写入，请清理后重试。',
          });
      }
    } catch (e) {
      if (mounted) _fail('下载失败：$e');
    }
  }

  (String, bool) _installMessage(InstallResult r) => switch (r.status) {
        InstallStatus.success => ('', false),
        InstallStatus.aborted => ('已取消安装。安装包已下载并校验通过，点“重试安装”继续。', false),
        InstallStatus.signature => ('安装包签名与当前版本不一致，已丢弃。请使用备用方式获取官方安装包。', true),
        InstallStatus.downgrade => ('安装包版本低于当前已安装版本，已丢弃。', true),
        InstallStatus.incompatible => ('安装包与本机不兼容（系统版本或 CPU 架构），请联系客服。', true),
        InstallStatus.storage => ('手机存储空间不足，请清理后点“重试安装”。', false),
        InstallStatus.invalid => ('安装包损坏或不是有效的安装包，已丢弃，请重试下载。', true),
        InstallStatus.blocked => ('系统或安全软件拦截了安装。请在系统弹窗中允许，或使用备用方式。', false),
        InstallStatus.conflict || InstallStatus.failure => ('安装失败${r.message == null ? '' : '：${r.message}'}', false),
      };

  Future<void> _install() async {
    final apk = _apk;
    if (apk == null || !mounted) return;
    final inst = widget.installer;
    try {
      if (!await inst.canRequestInstalls()) {
        if (mounted) setState(() => _phase = _Phase.needsPermission);
        await inst.openInstallPermission();
        return;
      }
      if (mounted) setState(() => _phase = _Phase.installing);
      final inspection = await inst.inspect(apk.path);
      if (!inspection.valid) return _fail('安装包无法解析，已丢弃，请重试下载。', discard: true);
      if (!inspection.samePackage) return _fail('这不是本应用的安装包，已丢弃。', discard: true);
      if (inspection.signatureMatches == false) {
        return _fail('安装包签名与当前版本不一致，已丢弃。请使用备用方式获取官方安装包。', discard: true);
      }
      final result = await inst.install(apk.path);
      if (!mounted) return;
      final (message, discard) = _installMessage(result);
      if (result.status != InstallStatus.success) _fail(message, discard: discard);
    } catch (e) {
      if (mounted) _fail('安装失败：$e');
    }
  }

  void _fail(String message, {bool discard = false}) {
    if (discard) {
      final f = _apk;
      _apk = null;
      if (f != null) unawaited(f.delete().then<void>((_) {}, onError: (Object _) {}));
    }
    if (!mounted) return;
    setState(() {
      _phase = _Phase.failed;
      _message = message;
    });
  }

  Future<void> _openExternal(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) return;
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {}
  }

  String _mb(int bytes) => (bytes / 1048576).toStringAsFixed(1);

  @override
  Widget build(BuildContext context) {
    final force = _info.forceUpdate;
    final busy = _phase == _Phase.downloading || _phase == _Phase.verifying || _phase == _Phase.installing;
    return AlertDialog(
      title: Row(
        children: [
          const Icon(Icons.system_update_rounded),
          const SizedBox(width: 8),
          Expanded(child: Text('发现新版本 v${_info.latestVersion}')),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (force)
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text('本次为必须更新：更新后才能继续使用。', style: TextStyle(fontSize: 12, color: Colors.redAccent)),
              ),
            Text(
              _info.changelog.isNotEmpty ? _info.changelog : '请更新到最新版本。聊天记录与角色卡保存在本机，覆盖安装不会丢失。',
              style: const TextStyle(fontSize: 13, height: 1.5),
            ),
            const SizedBox(height: 12),
            ..._status(),
          ],
        ),
      ),
      actions: _actions(force: force, busy: busy),
    );
  }

  List<Widget> _status() {
    switch (_phase) {
      case _Phase.prompt:
        return [
          if (!_canDownloadInApp)
            const Text('服务器未提供安装包校验信息，只能使用浏览器下载（备用）。', style: TextStyle(fontSize: 12, color: Colors.orange)),
        ];
      case _Phase.downloading:
        final total = _total;
        final ratio = (total != null && total > 0) ? (_received / total).clamp(0.0, 1.0) : null;
        return [
          LinearProgressIndicator(value: ratio),
          const SizedBox(height: 6),
          Text(
            total == null ? '已下载 ${_mb(_received)} MB · $_source' : '已下载 ${_mb(_received)} / ${_mb(total)} MB · $_source',
            style: const TextStyle(fontSize: 12),
          ),
        ];
      case _Phase.verifying:
        return [const LinearProgressIndicator(), const SizedBox(height: 6), const Text('正在校验安装包…', style: TextStyle(fontSize: 12))];
      case _Phase.needsPermission:
        return [const Text('请在系统设置里允许本应用“安装未知应用”，返回后会自动继续安装。', style: TextStyle(fontSize: 12))];
      case _Phase.installing:
        return [const LinearProgressIndicator(), const SizedBox(height: 6), const Text('正在调用系统安装器…', style: TextStyle(fontSize: 12))];
      case _Phase.failed:
        return [Text(_message, style: const TextStyle(fontSize: 12, color: Colors.redAccent))];
    }
  }

  List<Widget> _actions({required bool force, required bool busy}) {
    final backup = _info.backupUrl;
    return [
      if (!force && !busy) TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('稍后再说')),
      if (_phase == _Phase.downloading) TextButton(onPressed: () => _cancel?.cancel(), child: const Text('取消下载')),
      if (_phase == _Phase.needsPermission)
        FilledButton(onPressed: () => unawaited(widget.installer.openInstallPermission()), child: const Text('打开设置')),
      if (_phase == _Phase.failed || (_phase == _Phase.prompt && !_canDownloadInApp)) ...[
        if (_info.downloadUrl.isNotEmpty)
          TextButton(onPressed: () => _openExternal(_info.downloadUrl), child: const Text('浏览器下载（备用）')),
        if (backup.isNotEmpty) TextButton(onPressed: () => _openExternal(backup), child: const Text('备用链接')),
      ],
      if (_phase == _Phase.prompt && _canDownloadInApp) FilledButton(onPressed: _start, child: const Text('立即下载并安装')),
      if (_phase == _Phase.failed && _canDownloadInApp)
        FilledButton(onPressed: _apk != null ? _install : _start, child: Text(_apk != null ? '重试安装' : '重试下载')),
    ];
  }
}

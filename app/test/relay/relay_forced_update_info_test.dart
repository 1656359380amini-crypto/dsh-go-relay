import 'package:dsh_app/relay/relay_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('RelayForcedUpdateInfo.tryParse (REQ-19)', () {
    test('完整响应：带校验、大小、备用链接、最低版本', () {
      final info = RelayForcedUpdateInfo.tryParse({
        'ok': true,
        'hasUpdate': true,
        'forceUpdate': true,
        'latestVersion': '2.1.0',
        'minVersion': '2.0.5',
        'changelog': '修复若干问题',
        'downloadUrl': 'https://relay.creamai.top/dl/dsh-relay-2.1.0-arm64.apk',
        'backupUrl': 'https://pan.example.com/s/abc',
        'sha256': 'A' * 64,
        'sizeBytes': 284000000,
      });
      expect(info, isNotNull);
      expect(info!.forceUpdate, isTrue);
      expect(info.latestVersion, '2.1.0');
      expect(info.minVersion, '2.0.5');
      expect(info.sha256, 'A' * 64);
      expect(info.sizeBytes, 284000000);
      expect(info.backupUrl, 'https://pan.example.com/s/abc');
    });

    test('旧版服务端（无 sha256 等新字段）仍可解析，字段给空默认值', () {
      final info = RelayForcedUpdateInfo.tryParse({
        'ok': true,
        'hasUpdate': true,
        'latestVersion': '2.1.0',
        'downloadUrl': 'https://x/y.apk',
      });
      expect(info, isNotNull);
      expect(info!.forceUpdate, isTrue, reason: '缺省按强制处理，与旧行为一致');
      expect(info.sha256, isEmpty);
      expect(info.sizeBytes, isNull);
      expect(info.backupUrl, isEmpty);
    });

    test('没有更新或 ok=false 返回 null', () {
      expect(RelayForcedUpdateInfo.tryParse({'ok': true, 'hasUpdate': false}), isNull);
      expect(RelayForcedUpdateInfo.tryParse({'ok': false, 'hasUpdate': true}), isNull);
      expect(RelayForcedUpdateInfo.tryParse(<String, dynamic>{}), isNull);
    });
  });
}

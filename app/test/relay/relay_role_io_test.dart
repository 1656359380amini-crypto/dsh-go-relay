import 'dart:convert';

import 'package:dsh_app/relay/relay_role_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, Object?> _globalDoc({
  String name = '整体·白',
  String persona = '整体人设正文 GLOBAL_TEXT',
  List<String> pinned = const ['全局置顶 G_PIN'],
  String summary = '全局纪要 G_SUM',
}) => <String, Object?>{
  'format': kRelayRoleExportFormat,
  'schemaVersion': kRelayRoleSchemaVersion,
  'scope': 'global',
  'exportedAt': '2026-12-18T05:00:00.000Z',
  'globalPersona': <String, Object?>{'name': name, 'persona': persona},
  'globalMemory': <String, Object?>{'pinned': pinned, 'summary': summary},
};

Map<String, Object?> _sessionDoc({
  String sessionId = 's1',
  String name = '会话一·甲',
  String persona = '会话一人设 S1_TEXT',
  List<String> pinned = const ['会话一置顶 S1_PIN'],
  String summary = '会话一纪要 S1_SUM',
}) => <String, Object?>{
  'format': kRelayRoleExportFormat,
  'schemaVersion': kRelayRoleSchemaVersion,
  'scope': 'session',
  'exportedAt': '2026-12-18T05:00:00.000Z',
  'sessionId': sessionId,
  'sessionRole': <String, Object?>{'name': name, 'persona': persona},
  'sessionMemory': <String, Object?>{'pinned': pinned, 'summary': summary},
};

/// 铺满：整体人设 + 全局记忆 + s1 单独角色/记忆 + s2 单独角色（无记忆）。
Future<void> _seedAll() async {
  await RelayRoleIo.saveGlobalPersona(
    const RelayRolePersona(name: '整体·白', persona: '整体人设正文 GLOBAL_TEXT'),
  );
  await RelayRoleIo.saveGlobalMemory(
    const RelayRoleMemory(pinned: ['全局置顶 G_PIN'], summary: '全局纪要 G_SUM'),
  );
  await RelayRoleIo.saveSessionRole(
    's1',
    const RelayRolePersona(name: '会话一·甲', persona: '会话一人设 S1_TEXT'),
  );
  await RelayRoleIo.saveSessionMemory(
    's1',
    const RelayRoleMemory(pinned: ['会话一置顶 S1_PIN'], summary: '会话一纪要 S1_SUM'),
  );
  await RelayRoleIo.saveSessionRole(
    's2',
    const RelayRolePersona(name: '会话二·乙', persona: '会话二人设 S2_TEXT'),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('ACC-18 导入优先级与记忆隔离', () {
    test('整体导入写全局人设 + 全局记忆，所有会话都读到它', () async {
      final result = await RelayRoleIo.importGlobalRoleJson(
        jsonEncode(_globalDoc()),
      );
      expect(result.scope, 'global');
      expect(result.personaName, '整体·白');

      for (final sid in ['s1', 's2', 's3']) {
        final effective = await RelayRoleIo.loadEffectivePersona(sid);
        expect(effective.source, RelayRoleSource.global, reason: '整体人设作用于全部会话');
        expect(effective.name, '整体·白');
        expect(effective.text, '整体人设正文 GLOBAL_TEXT');
      }
      final memory = await RelayRoleIo.loadEffectiveMemory('s1');
      expect(memory.source, RelayRoleSource.global);
      expect(memory.memory.summary, '全局纪要 G_SUM');
      expect(memory.memory.pinned, ['全局置顶 G_PIN']);

      final all = await RelayRoleIo.loadEffectivePersonas(['s1', 's2', 's3']);
      expect(
        all.values.every((e) => e.source == RelayRoleSource.global),
        isTrue,
      );
    });

    test('会话单独导入只作用于当前会话，优先级高于整体人设', () async {
      await RelayRoleIo.importGlobalRoleJson(jsonEncode(_globalDoc()));
      await RelayRoleIo.importSessionRoleJson('s1', jsonEncode(_sessionDoc()));

      final s1 = await RelayRoleIo.loadEffectivePersona('s1');
      expect(s1.source, RelayRoleSource.session, reason: '会话单独角色优先级更高');
      expect(s1.name, '会话一·甲');
      expect(s1.text, '会话一人设 S1_TEXT');

      final s2 = await RelayRoleIo.loadEffectivePersona('s2');
      expect(s2.source, RelayRoleSource.global, reason: '别的会话仍用整体人设');
      expect(s2.name, '整体·白');
      expect(await RelayRoleIo.loadSessionRole('s2'), isNull);

      final m1 = await RelayRoleIo.loadEffectiveMemory('s1');
      expect(m1.source, RelayRoleSource.session);
      expect(m1.memory.summary, '会话一纪要 S1_SUM');
      final m2 = await RelayRoleIo.loadEffectiveMemory('s2');
      expect(m2.source, RelayRoleSource.global);
      expect(m2.memory.summary, '全局纪要 G_SUM');
    });

    test('移除会话单独角色后回退整体人设；再移除返回 false', () async {
      await RelayRoleIo.importGlobalRoleJson(jsonEncode(_globalDoc()));
      await RelayRoleIo.importSessionRoleJson('s1', jsonEncode(_sessionDoc()));
      expect(
        (await RelayRoleIo.loadEffectivePersona('s1')).source,
        RelayRoleSource.session,
      );

      expect(await RelayRoleIo.removeSessionRole('s1'), isTrue);
      final after = await RelayRoleIo.loadEffectivePersona('s1');
      expect(after.source, RelayRoleSource.global);
      expect(after.name, '整体·白');
      expect(await RelayRoleIo.removeSessionRole('s1'), isFalse);
      expect(await RelayRoleIo.loadSessionRole('s1'), isNull);
    });

    test('没有整体人设时移除会话单独角色，回退 none', () async {
      await RelayRoleIo.saveSessionRole(
        's1',
        const RelayRolePersona(name: '单人设', persona: '单人设正文'),
      );
      expect(
        (await RelayRoleIo.loadEffectivePersona('s1')).source,
        RelayRoleSource.session,
      );
      await RelayRoleIo.removeSessionRole('s1');
      final after = await RelayRoleIo.loadEffectivePersona('s1');
      expect(after.source, RelayRoleSource.none);
      expect(after.hasRole, isFalse);
    });

    test('全局记忆 / 会话记忆隔离存储，互不串、不合并', () async {
      await RelayRoleIo.saveGlobalMemory(
        const RelayRoleMemory(pinned: ['G1'], summary: 'GS'),
      );
      await RelayRoleIo.saveSessionMemory(
        's1',
        const RelayRoleMemory(pinned: ['S1'], summary: 'SS'),
      );

      final g = await RelayRoleIo.loadGlobalMemory();
      expect(g.pinned, ['G1']);
      expect(g.summary, 'GS', reason: '全局记忆里没有会话记忆的内容');

      final s1 = await RelayRoleIo.loadSessionMemory('s1');
      expect(s1.pinned, ['S1']);
      expect(s1.summary, 'SS');

      expect(
        await RelayRoleIo.loadSessionMemory('s2'),
        const RelayRoleMemory(),
        reason: '别的会话没有会话记忆',
      );

      final e1 = await RelayRoleIo.loadEffectiveMemory('s1');
      expect(e1.source, RelayRoleSource.session);
      expect(e1.memory.pinned, ['S1'], reason: '会话记忆独占，不与全局合并');
      expect(e1.memory.summary, 'SS');

      final e2 = await RelayRoleIo.loadEffectiveMemory('s2');
      expect(e2.source, RelayRoleSource.global);
      expect(e2.memory.summary, 'GS');

      expect(await RelayRoleIo.removeSessionMemory('s1'), isTrue);
      final fallback = await RelayRoleIo.loadEffectiveMemory('s1');
      expect(fallback.source, RelayRoleSource.global);
      expect(fallback.memory.summary, 'GS');
      expect(
        (await RelayRoleIo.loadGlobalMemory()).summary,
        'GS',
        reason: '全局记忆不受影响',
      );
    });

    test('整体导入不覆盖已存在的会话单独角色与会话记忆', () async {
      await RelayRoleIo.saveSessionRole(
        's1',
        const RelayRolePersona(name: '单独', persona: '单独正文'),
      );
      await RelayRoleIo.saveSessionMemory(
        's1',
        const RelayRoleMemory(pinned: ['单独置顶'], summary: '单独纪要'),
      );

      await RelayRoleIo.importGlobalRoleJson(jsonEncode(_globalDoc()));

      expect(
        (await RelayRoleIo.loadEffectivePersona('s1')).source,
        RelayRoleSource.session,
      );
      expect((await RelayRoleIo.loadEffectivePersona('s1')).name, '单独');
      expect(
        (await RelayRoleIo.loadEffectiveMemory('s1')).memory.summary,
        '单独纪要',
      );
      expect(
        (await RelayRoleIo.loadEffectivePersona('s2')).source,
        RelayRoleSource.global,
      );
      expect(await RelayRoleIo.listSessionRoleIds(), ['s1']);
    });

    test('会话单独导入不动全局人设、全局记忆和其他会话', () async {
      await RelayRoleIo.importGlobalRoleJson(jsonEncode(_globalDoc()));
      await RelayRoleIo.saveSessionRole(
        's2',
        const RelayRolePersona(name: '其它会话', persona: '其它正文'),
      );

      await RelayRoleIo.importSessionRoleJson('s1', jsonEncode(_sessionDoc()));

      expect((await RelayRoleIo.loadGlobalPersona())!.name, '整体·白');
      expect((await RelayRoleIo.loadGlobalMemory()).summary, '全局纪要 G_SUM');
      expect((await RelayRoleIo.loadSessionRole('s2'))!.name, '其它会话');
      expect(await RelayRoleIo.listSessionRoleIds(), ['s1', 's2']);
    });

    test('跨 scope 导入与坏文件抛 FormatException 且不改状态', () async {
      await RelayRoleIo.importGlobalRoleJson(
        jsonEncode(_globalDoc(name: '原·整体')),
      );
      final before = await RelayRoleIo.loadGlobalPersona();

      await expectLater(
        RelayRoleIo.importSessionRoleJson('s1', jsonEncode(_globalDoc())),
        throwsFormatException,
      );
      await expectLater(
        RelayRoleIo.importGlobalRoleJson(jsonEncode(_sessionDoc())),
        throwsFormatException,
      );
      await expectLater(
        RelayRoleIo.importGlobalRoleJson('not json'),
        throwsFormatException,
      );
      await expectLater(
        RelayRoleIo.importGlobalRoleJson(
          jsonEncode(<String, Object?>{
            'format': kRelayRoleExportFormat,
            'schemaVersion': 2,
            'scope': 'global',
          }),
        ),
        throwsFormatException,
      );

      expect(await RelayRoleIo.loadGlobalPersona(), before);
      expect(await RelayRoleIo.loadSessionRole('s1'), isNull);
    });

    test('parseExportJson 只认白名单，scope 字段正确', () {
      final g = RelayRoleIo.parseExportJson(jsonEncode(_globalDoc()));
      expect(g.isGlobal, isTrue);
      expect(g.isSession, isFalse);
      expect(g.persona.name, '整体·白');
      expect(g.memory.summary, '全局纪要 G_SUM');

      final s = RelayRoleIo.parseExportJson(jsonEncode(_sessionDoc()));
      expect(s.isSession, isTrue);
      expect(s.sessionId, 's1');
      expect(s.persona.name, '会话一·甲');
    });
  });

  group('ACC-19 两种导出互不串入、无账号/Key/余额、预览', () {
    test('整体导出：只有全局人设 + 全局记忆，不带会话单独角色 / 会话记忆', () async {
      await _seedAll();
      final raw = await RelayRoleIo.exportGlobalRoleJson();
      final map = jsonDecode(raw) as Map<String, dynamic>;

      expect(
        map.keys.toSet(),
        kRelayRoleGlobalExportKeys,
        reason: '顶层字段必须恰为白名单',
      );
      expect(map['format'], kRelayRoleExportFormat);
      expect(map['schemaVersion'], kRelayRoleSchemaVersion);
      expect(map['scope'], 'global');
      expect(map['globalPersona'], <String, Object?>{
        'name': '整体·白',
        'persona': '整体人设正文 GLOBAL_TEXT',
      });
      expect(map['globalMemory'], <String, Object?>{
        'pinned': ['全局置顶 G_PIN'],
        'summary': '全局纪要 G_SUM',
      });

      expect(raw.contains('S1_TEXT'), isFalse);
      expect(raw.contains('S1_PIN'), isFalse);
      expect(raw.contains('S1_SUM'), isFalse);
      expect(raw.contains('会话一·甲'), isFalse);
      expect(raw.contains('S2_TEXT'), isFalse);
      expect(raw.contains('会话二·乙'), isFalse);
      expect(map.containsKey('sessionId'), isFalse);
      expect(map.containsKey('sessionRole'), isFalse);
      expect(map.containsKey('sessionMemory'), isFalse);
    });

    test('单独导出：只当前会话，不带整体人设与其他角色', () async {
      await _seedAll();
      final raw = await RelayRoleIo.exportSessionRoleJson('s1');
      final map = jsonDecode(raw) as Map<String, dynamic>;

      expect(map.keys.toSet(), kRelayRoleSessionExportKeys);
      expect(map['scope'], 'session');
      expect(map['sessionId'], 's1');
      expect(map['sessionRole'], <String, Object?>{
        'name': '会话一·甲',
        'persona': '会话一人设 S1_TEXT',
      });
      expect(map['sessionMemory'], <String, Object?>{
        'pinned': ['会话一置顶 S1_PIN'],
        'summary': '会话一纪要 S1_SUM',
      });

      expect(raw.contains('整体人设正文 GLOBAL_TEXT'), isFalse);
      expect(raw.contains('整体·白'), isFalse);
      expect(raw.contains('GLOBAL_TEXT'), isFalse);
      expect(raw.contains('G_PIN'), isFalse);
      expect(raw.contains('G_SUM'), isFalse);
      expect(raw.contains('S2_TEXT'), isFalse);
      expect(raw.contains('会话二·乙'), isFalse);
      expect(map.containsKey('globalPersona'), isFalse);
      expect(map.containsKey('globalMemory'), isFalse);
    });

    test('两种导出都不含账号 / Key / 余额', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'deepseek_api_key': 'sk-relay-LEAK-KEY-0001',
        'relay_balance_usd': '888.88',
        'relay_account_email_masked': 'leak***@example.com',
        'relay_client_device_id': 'dsh-leak-device',
        'relay_account_user_id': '10086',
        'relay_secret_token': 'TOKEN-LEAK-999',
      });
      await _seedAll();

      final exports = <String>[
        await RelayRoleIo.exportGlobalRoleJson(),
        await RelayRoleIo.exportSessionRoleJson('s1'),
      ];
      for (final raw in exports) {
        for (final leak in [
          'sk-relay-LEAK-KEY-0001',
          '888.88',
          'leak***@example.com',
          'dsh-leak-device',
          '10086',
          'TOKEN-LEAK-999',
        ]) {
          expect(raw.contains(leak), isFalse, reason: '导出不得含 $leak');
        }
        final lower = raw.toLowerCase();
        for (final word in [
          'account',
          'email',
          'apikey',
          'api_key',
          'balance',
          'token',
          'userid',
          'keyprefix',
        ]) {
          expect(lower.contains(word), isFalse, reason: '导出不得出现字段 $word');
        }
      }
    });

    test('导出前预览：返回可显示摘要对象，数字与导出内容一致', () async {
      await _seedAll();

      final g = await RelayRoleIo.previewGlobalExport();
      expect(g.scope, 'global');
      expect(g.title, isNotEmpty);
      expect(g.sessionId, isNull);
      expect(g.personaName, '整体·白');
      expect(g.personaChars, '整体人设正文 GLOBAL_TEXT'.length);
      expect(g.pinnedCount, 1);
      expect(g.summaryChars, '全局纪要 G_SUM'.length);
      expect(g.excludedSessionRoleCount, 2);
      expect(g.excludedSessionMemoryCount, 1);
      expect(g.lines, isNotEmpty);
      expect(g.text, contains('整体'));
      expect(g.text, contains('不含'));
      expect(g.toJson()['scope'], 'global');

      final s = await RelayRoleIo.previewSessionExport('s1');
      expect(s.scope, 'session');
      expect(s.sessionId, 's1');
      expect(s.personaName, '会话一·甲');
      expect(s.personaChars, '会话一人设 S1_TEXT'.length);
      expect(s.pinnedCount, 1);
      expect(s.summaryChars, '会话一纪要 S1_SUM'.length);
      expect(s.text, contains('s1'));
      expect(s.text, contains('不含'));

      // 预览不写存储：导出的内容仍等于预览所述。
      final map = jsonDecode(
        await RelayRoleIo.exportSessionRoleJson('s1'),
      ) as Map<String, dynamic>;
      expect((map['sessionRole'] as Map)['name'], s.personaName);
      expect((map['sessionMemory'] as Map)['pinned'].length, s.pinnedCount);
    });

    test('导出 JSON 往返导入后状态一致（整体 / 单独）', () async {
      await _seedAll();
      final globalRaw = await RelayRoleIo.exportGlobalRoleJson();
      final sessionRaw = await RelayRoleIo.exportSessionRoleJson('s1');

      await RelayRoleIo.clearAllRoleData();
      expect(await RelayRoleIo.loadGlobalPersona(), isNull);
      expect(await RelayRoleIo.loadSessionRole('s1'), isNull);

      await RelayRoleIo.importGlobalRoleJson(globalRaw);
      expect((await RelayRoleIo.loadGlobalPersona())!.name, '整体·白');
      expect((await RelayRoleIo.loadGlobalMemory()).summary, '全局纪要 G_SUM');
      expect(await RelayRoleIo.loadSessionRole('s1'), isNull);

      await RelayRoleIo.importSessionRoleJson('s9', sessionRaw);
      expect((await RelayRoleIo.loadSessionRole('s9'))!.name, '会话一·甲');
      expect(
        (await RelayRoleIo.loadSessionMemory('s9')).summary,
        '会话一纪要 S1_SUM',
      );
      expect(
        (await RelayRoleIo.loadEffectivePersona('s9')).source,
        RelayRoleSource.session,
      );
      expect(
        await RelayRoleIo.loadSessionRole('s1'),
        isNull,
        reason: '单独导出只回填传入的那个 sessionId',
      );
    });

    test('单独导出未知会话不抛错，返回空角色空记忆', () async {
      await _seedAll();
      final raw = await RelayRoleIo.exportSessionRoleJson('no-such-session');
      final map = jsonDecode(raw) as Map<String, dynamic>;
      expect(map['sessionId'], 'no-such-session');
      expect(map['sessionRole'], <String, Object?>{'name': '', 'persona': ''});
      expect(map['sessionMemory'], <String, Object?>{
        'pinned': <Object?>[],
        'summary': '',
      });
    });
  });

  test('本地备份：单独人设即使没有记忆也不读取全局隐私', () async {
    SharedPreferences.setMockInitialValues({});
    await RelayRoleIo.saveGlobalMemory(
      const RelayRoleMemory(pinned: ['global fixture']),
    );
    await RelayRoleIo.saveSessionRole(
      'private-session',
      const RelayRolePersona(name: 'session', persona: 'local'),
    );
    final scoped = await RelayRoleIo.loadEffectiveMemory('private-session');
    expect(scoped.source, RelayRoleSource.session);
    expect(scoped.memory.pinned, isEmpty);
    expect(
      (await RelayRoleIo.loadEffectiveMemory('ordinary-session')).memory.pinned,
      ['global fixture'],
    );
    await RelayRoleIo.removeSessionOverride('private-session');
    expect(
      (await RelayRoleIo.loadEffectiveMemory('private-session')).memory.pinned,
      ['global fixture'],
    );
  });
}

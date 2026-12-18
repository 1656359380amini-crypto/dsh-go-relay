import 'dart:convert';

import 'package:dsh_app/relay/relay_role_export.dart';
import 'package:dsh_app/relay/relay_role_io.dart';
import 'package:dsh_app/relay/relay_role_management.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('explicit primary persona always comes first, with remaining sources in stable order', () {
    expect(roleExportSourceOrder(['first', 'main', 'last', 'main'], 'main'), ['main', 'first', 'last']);
    expect(roleExportSourceOrder(['first', 'last'], 'removed'), ['first', 'last']);
  });
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  final inputs = [
    const RelayRoleExportInput(
      label: '第一段',
      definition: 'base role fixture',
      memory: RelayRoleMemory(pinned: ['memory-private']),
    ),
    const RelayRoleExportInput(
      label: '第二段',
      definition: 'other role fixture',
      memory: RelayRoleMemory(summary: 'chosen only'),
    ),
    const RelayRoleExportInput(label: '重复', definition: 'base role fixture'),
  ];

  test(
    'multiple persona fragments merge locally, identical fragments dedup, default excludes memory and source ids',
    () {
      final out = composePortableRole('合成角色', inputs);
      final doc = utf8.decode(out.encode());
      expect(out.persona.persona, contains('other role fixture'));
      expect('base role fixture'.allMatches(out.persona.persona), hasLength(1));
      expect(doc, isNot(contains('memory-private')));
      expect(doc, isNot(contains('chosen only')));
      expect(doc, isNot(contains('sessionId')));
      expect(out.memory.isEmpty, isTrue);
    },
  );

  test('explicit memory opt-in exports only participants, separate from persona', () {
    final out = composePortableRole('合成角色', inputs, includeMemory: true);
    expect(out.memory.pinned, ['memory-private']);
    expect(out.memory.summary, 'chosen only');
    expect(out.persona.persona, isNot(contains('memory-private')));
    expect(roleDocumentName(r'C:\private\测试.JSON'), '测试.json');
  });

  test('only basename is readable, clear persona preserves scope memory and falls back immediately', () async {
    final doc = RelayRoleIo.parseExportJson(utf8.decode(composePortableRole('整体', [inputs.first]).encode()));
    final local = RelayRoleIo.parseExportJson(
      utf8.decode(composePortableRole('当前', [inputs.first], includeMemory: true).encode()),
    );
    await RelayRoleManagement.apply(chatId: null, filename: '/folder/整体文件.json', doc: doc);
    await RelayRoleManagement.apply(chatId: 'fixture', filename: r'C:\folder\月下侦探.JSON', doc: local);
    final scoped = await RelayRoleManagement.load('fixture');
    expect(scoped.display, '月下侦探');
    expect(scoped.source, RelayRoleSource.session);
    expect(await RelayRoleIo.tavernRoleContext('fixture'), isNot(contains('月下侦探')));
    await RelayRoleManagement.clearPersona('fixture');
    final fallback = await RelayRoleManagement.load('fixture');
    expect(fallback.display, '整体文件');
    expect(fallback.source, RelayRoleSource.global);
    expect((await RelayRoleIo.loadSessionMemory(RelayRoleIo.tavernScope('fixture'))).pinned, ['memory-private']);
  });
}

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/relay/relay_role_io.dart';
import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CaptureModel extends TavernModelClient {
  final requests = <String>[];

  @override
  Stream<ModelDelta> generate({
    required TavernModelConfig config,
    required Map<String, Object?> body,
    required ModelCancellation cancellation,
    void Function(int attempt)? onRequestStarted,
  }) async* {
    requests.add(jsonEncode(body));
    yield const ModelText('fixture reply');
    yield const ModelFinished('stop');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('real Tavern sends apply imported global and correct session role without re-writing old requests', () async {
    SharedPreferences.setMockInitialValues({});
    final tmp = await Directory.systemTemp.createTemp('relay-role-live-mock-');
    final capture = _CaptureModel();
    final engine = await TavernEngine.openDirectory(
      tmp,
      config: TavernModelConfig(apiKey: () async => 'fixture-only', model: 'fixture'),
      modelClient: capture,
      localRoleForChat: RelayRoleIo.tavernRoleContext,
    );
    addTearDown(() async {
      await engine.close();
      await tmp.delete(recursive: true);
    });
    final card = await engine.importCard(
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'spec': 'chara_card_v2',
            'spec_version': '2.0',
            'data': {'name': 'Fixture', 'description': 'original card', 'first_mes': 'hello'},
          }),
        ),
      ),
    );
    final existing = await engine.createChat(card.id);

    Future<String> send(String id, String text) async {
      final old = capture.requests.length;
      final events = await engine.send(id, text).toList();
      expect(events.whereType<TavernTurnDone>(), hasLength(1));
      expect(capture.requests.length, old + 1);
      return capture.requests.last;
    }

    final before = await send(existing, 'prior local message');
    await RelayRoleIo.importGlobalRoleJson(
      jsonEncode({
        'format': kRelayRoleExportFormat,
        'schemaVersion': kRelayRoleSchemaVersion,
        'scope': 'global',
        'globalPersona': {'name': 'Global', 'persona': 'GLOBAL_CHARACTER_FIXTURE'},
        'globalMemory': {
          'pinned': ['GLOBAL_MEMORY_FIXTURE'],
          'summary': '',
        },
      }),
    );
    final preview = await RelayRoleIo.previewGlobalExport();
    expect(preview.personaName, 'Global');
    expect(capture.requests, hasLength(1), reason: 'import and preview never make model requests');

    final created = await engine.createChat(card.id);
    final existingApplied = await send(existing, 'next in existing chat');
    expect(existingApplied, contains('GLOBAL_CHARACTER_FIXTURE'));
    expect(existingApplied, contains('GLOBAL_MEMORY_FIXTURE'));
    final newApplied = await send(created, 'first in new chat');
    expect(newApplied, contains('GLOBAL_CHARACTER_FIXTURE'));
    expect(capture.requests.first, before);
    expect(before, isNot(contains('GLOBAL_CHARACTER_FIXTURE')));

    final scope = RelayRoleIo.tavernScope(existing);
    await RelayRoleIo.importSessionRoleJson(
      scope,
      jsonEncode({
        'format': kRelayRoleExportFormat,
        'schemaVersion': kRelayRoleSchemaVersion,
        'scope': 'session',
        'sessionId': 'import-fixture',
        'sessionRole': {'name': 'Private', 'persona': 'ONE_CHAT_ROLE_FIXTURE'},
        'sessionMemory': {
          'pinned': ['ONE_CHAT_MEMORY_FIXTURE'],
          'summary': '',
        },
      }),
    );
    final targeted = await send(existing, 'now scoped');
    expect(targeted, contains('ONE_CHAT_ROLE_FIXTURE'));
    expect(targeted, contains('ONE_CHAT_MEMORY_FIXTURE'));
    expect(targeted, isNot(contains('GLOBAL_MEMORY_FIXTURE')));
    final untouched = await send(created, 'not that scope');
    expect(untouched, contains('GLOBAL_MEMORY_FIXTURE'));
    expect(untouched, isNot(contains('ONE_CHAT_MEMORY_FIXTURE')));

    await RelayRoleIo.removeSessionOverride(scope);
    final fallback = await send(existing, 'scope removed');
    expect(fallback, contains('GLOBAL_CHARACTER_FIXTURE'));
    expect(fallback, isNot(contains('ONE_CHAT_ROLE_FIXTURE')));
    expect(fallback, isNot(contains('ONE_CHAT_MEMORY_FIXTURE')));
  });
}

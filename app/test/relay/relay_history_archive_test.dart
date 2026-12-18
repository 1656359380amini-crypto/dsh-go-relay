import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:flutter_test/flutter_test.dart';

Future<TavernEngine> engine() async {
  final tmp = await Directory.systemTemp.createTemp('relay-history-fixture-');
  final t = await TavernEngine.openDirectory(tmp);
  addTearDown(() async {
    await t.close();
    await tmp.delete(recursive: true);
  });
  return t;
}

Future<String> fixtureChat(TavernEngine t) async {
  final card = await t.importCard(
    Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'spec': 'chara_card_v2',
          'spec_version': '2.0',
          'data': {'name': 'synthetic', 'description': 'PRIVATE_CARD_PROMPT', 'first_mes': 'first line'},
        }),
      ),
    ),
  );
  return t.createChat(card.id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('fresh install merge preserves visible transcriptions and branches, is idempotent', () async {
    final source = await engine();
    final id = await fixtureChat(source);
    final start = (await source.path(id)).single;
    final branch = await source.narrate(id, 'normal branch');
    await source.selectNode(id, start.nodeId);
    await source.narrate(id, 'alternate branch');
    final token = 'sk-relay-${List.filled(48, 'a').join()}';
    await source.sendOnly(id, 'visible message with $token');
    await source.setHidden(id, branch.nodeId, true);
    final archive = await source.exportConversationHistory();
    final encoded = archive.encode();
    final raw = utf8.decode(encoded);
    expect(raw, isNot(contains('PRIVATE_CARD_PROMPT')));
    expect(raw, isNot(contains('normal branch')));
    expect(raw, isNot(contains(token)));
    expect(raw, contains('alternate branch'));
    expect(raw, contains('first line'));
    expect(raw, contains('visible message'));
    final incoming = TavernHistoryArchive.decode(encoded);
    final target = await engine();
    final first = await target.restoreConversationHistory(incoming);
    expect(first.added, 1);
    final restored = await target.exportConversationHistory();
    expect(restored.chats.single.contentDigest, archive.chats.single.contentDigest);
    expect(restored.chats.single.updatedAt, archive.chats.single.updatedAt);
    expect((await target.restoreConversationHistory(incoming)).duplicates, 1);
    expect((await target.exportConversationHistory()).chats.length, 1);
  });

  test('different history with same source is a separate copy, never overwrites existing content', () async {
    final source = await engine();
    final input = await fixtureChat(source);
    final target = await engine();
    await source.narrate(input, 'first state');
    final old = await source.exportConversationHistory();
    await target.restoreConversationHistory(old);
    await source.narrate(input, 'second state');
    final next = await source.exportConversationHistory();
    final plan = await target.previewConversationHistory(next);
    expect(plan.conflicts, 1);
    expect((await target.exportConversationHistory()).chats.length, 1);
    final applied = await target.restoreConversationHistory(next);
    expect(applied.conflicts, 1);
    final after = await target.exportConversationHistory();
    expect(after.chats.map((e) => e.contentDigest).toSet(), {
      old.chats.single.contentDigest,
      next.chats.single.contentDigest,
    });
    expect((await target.restoreConversationHistory(next)).duplicates, 1);
    expect((await target.exportConversationHistory()).chats.length, 2);
  });

  test('altered content or invalid selection is rejected before any database mutation', () async {
    final source = await engine();
    await fixtureChat(source);
    final original = (await source.exportConversationHistory()).encode();
    final raw = jsonDecode(utf8.decode(original)) as Map<String, dynamic>;
    final rows = raw['chats'] as List;
    (rows.single as Map)['title'] = 'tampered';
    final changed = Uint8List.fromList(utf8.encode(jsonEncode(raw)));
    expect(() => TavernHistoryArchive.decode(changed), throwsFormatException);
    (rows.single as Map)['root'] = 99999;
    final malformed = Uint8List.fromList(utf8.encode(jsonEncode(raw)));
    expect(() => TavernHistoryArchive.decode(malformed), throwsFormatException);
  });
}

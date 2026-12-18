part of 'engine.dart';

const _historySource = 'relayHistorySourceId';
const _historyCharacter = 'relayHistoryCharacterLabel';
final _historyRelayKey = RegExp(r'\bsk-relay-[0-9a-fA-F]{48}\b');
String _maskHistoryKeys(String value) => value.replaceAll(_historyRelayKey, '[中转站密钥已遮蔽]');

extension TavernConversationHistory on TavernEngine {
  Future<TavernHistoryArchive> exportConversationHistory() => _operation(() async {
    final labels = <String, String>{for (final c in await _characters()) c.id: c.name};
    return TavernHistoryArchive(
      createdAt: _clock().toUtc(),
      chats: [for (final c in _store.listChats()) _historyRecord(c, labels)],
    );
  });

  Future<TavernHistoryMerge> previewConversationHistory(TavernHistoryArchive archive) => _operation(() async {
    final labels = <String, String>{for (final c in await _characters()) c.id: c.name};
    return _historyPlan(archive, labels).result;
  });

  Future<TavernHistoryMerge> restoreConversationHistory(TavernHistoryArchive archive) => _operation(() async {
    final labels = <String, String>{for (final c in await _characters()) c.id: c.name};
    if (_historyPlan(archive, labels).pending.isEmpty) return _historyPlan(archive, labels).result;

    // Archive inputs are never loaded as cards. The history-only card is
    // compiled into the app: no scripts, tool policies, assets, macros, or
    // prompt instructions come from the archive.
    final card = await _importCard(
      Uint8List.fromList(
        utf8.encode(
          jsonEncode(<String, Object?>{
            'spec': 'chara_card_v2',
            'spec_version': '2.0',
            'data': <String, Object?>{
              'name': '历史会话',
              'description': '',
              'personality': '',
              'scenario': '',
              'first_mes': '',
              'mes_example': '',
              'creator_notes': '',
              'system_prompt': '',
              'post_history_instructions': '',
              'alternate_greetings': <String>[],
              'tags': <String>[],
              'creator': '',
              'character_version': '',
              'extensions': <String, Object?>{},
            },
          }),
        ),
      ),
      fileName: 'local-history-placeholder.json',
    );

    // Recheck inside the transaction: another restore or local message may
    // have committed while the safe placeholder was created.
    final result = _store.transaction(() {
      final plan = _historyPlan(archive, labels);
      for (final entry in plan.pending) {
        final chat = entry.chat;
        final id = _store.createChat(
          characterId: card.id,
          title: chat.title,
          metadata: {_historySource: chat.sourceId, _historyCharacter: chat.characterLabel},
        );
        final ids = _store.appendImportedNodes(id, [
          for (var i = 0; i < chat.messages.length; i++)
            StoredChatImportNode(
              key: '$i',
              parentKey: chat.messages[i].parent?.toString(),
              role: chat.messages[i].role,
              speaker: chat.messages[i].speaker,
              text: chat.messages[i].text,
              at: chat.messages[i].at,
              hidden: chat.messages[i].hidden,
              state: const {},
              extra: const {},
              original: const {},
            ),
        ]);
        _store.restoreSelection(
          id,
          selectedRootId: ids[chat.selectedRoot?.toString()],
          selectedChildren: {
            for (var i = 0; i < chat.messages.length; i++) ids['$i']!: ids[chat.messages[i].selectedChild?.toString()],
          },
        );
        _store.restoreImportedChatTimes(id, createdAt: chat.createdAt, updatedAt: chat.updatedAt);
      }
      return plan.result;
    });
    _notifyLists();
    return result;
  });

  TavernHistoryChat _historyRecord(TavernChatSummary summary, Map<String, String> labels) {
    final chat = _store.chat(summary.id);
    final nodes = _store.allNodes(chat.id);
    final visible = [
      for (final node in nodes)
        if (!node.message.hidden && node.message.role != TavernRole.system) node,
    ];
    final index = {for (var i = 0; i < visible.length; i++) visible[i].message.nodeId: i};
    final byId = {for (final node in nodes) node.message.nodeId: node};
    final nearestParent = <String, int?>{};
    for (final node in nodes) {
      final id = node.message.nodeId;
      nearestParent[id] = index[id] ?? nearestParent[node.message.parentId];
    }
    int? visibleSelection(String? id) {
      while (id != null && !index.containsKey(id)) {
        id = byId[id]?.selectedChildId;
      }
      return index[id];
    }

    return TavernHistoryChat(
      sourceId: chat.metadata[_historySource] is String ? chat.metadata[_historySource]! as String : chat.id,
      title: chat.title,
      characterLabel: chat.metadata[_historyCharacter] is String
          ? chat.metadata[_historyCharacter]! as String
          : labels[chat.characterId] ?? '',
      createdAt: chat.createdAt,
      updatedAt: chat.updatedAt,
      selectedRoot: visibleSelection(chat.selectedRootId),
      messages: [
        for (final n in visible)
          TavernHistoryMessage(
            role: n.message.role,
            speaker: n.message.speaker,
            text: _maskHistoryKeys(n.message.text),
            at: n.message.at,
            hidden: false,
            parent: nearestParent[n.message.parentId],
            selectedChild: visibleSelection(n.selectedChildId),
          ),
      ],
    );
  }

  ({TavernHistoryMerge result, List<({TavernHistoryChat chat, bool conflict})> pending}) _historyPlan(
    TavernHistoryArchive archive,
    Map<String, String> labels,
  ) {
    final records = [for (final c in _store.listChats()) _historyRecord(c, labels)];
    final identities = {for (final c in records) c.identity};
    final sourceIds = {for (final c in records) c.sourceId};
    final pending = <({TavernHistoryChat chat, bool conflict})>[];
    var duplicates = 0;
    var conflicts = 0;
    for (final chat in archive.chats) {
      if (!identities.add(chat.identity)) {
        duplicates++;
        continue;
      }
      final conflict = !sourceIds.add(chat.sourceId);
      if (conflict) conflicts++;
      pending.add((chat: chat, conflict: conflict));
    }
    return (
      result: TavernHistoryMerge(added: pending.length - conflicts, duplicates: duplicates, conflicts: conflicts),
      pending: pending,
    );
  }
}

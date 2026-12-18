import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_tavern/dsh_tavern.dart';

import 'relay_role_io.dart';

String safeRoleLabel(String input) {
  final last = input.replaceAll('\\', '/').split('/').last;
  final name = last
      .replaceFirst(RegExp(r'\.json$', caseSensitive: false), '')
      .replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f\u200e\u200f\u202a-\u202e\u2066-\u2069]'), '')
      .trim();
  return String.fromCharCodes(name.runes.take(64));
}

String roleDocumentName(String name) {
  final safe = safeRoleLabel(name).replaceAll(RegExp(r'[:*?"<>|]'), '_');
  final stem = safe.isEmpty ? 'tavern-role' : safe;
  return '$stem.json';
}

String _copyText(String text, int limit) => String.fromCharCodes(
  text.trim().replaceAll(RegExp(r'\bsk-relay-[0-9a-fA-F]{48}\b'), '[中转站密钥已遮蔽]').runes.take(limit),
);

final class RelayRoleExportInput {
  const RelayRoleExportInput({required this.label, required this.definition, this.memory = const RelayRoleMemory()});
  final String label;
  final String definition;
  final RelayRoleMemory memory;
}

final class RelayPortableRole {
  const RelayPortableRole({required this.persona, required this.memory});
  final RelayRolePersona persona;
  final RelayRoleMemory memory;

  /// The new UI lets the owner explicitly choose either destination.
  Uint8List encode() => Uint8List.fromList(
    utf8.encode(
      jsonEncode({
        'format': kRelayRoleExportFormat,
        'schemaVersion': kRelayRoleSchemaVersion,
        'scope': 'global',
        'exportedAt': DateTime.now().toUtc().toIso8601String(),
        'globalPersona': persona.toJson(),
        'globalMemory': memory.toJson(),
      }),
    ),
  );
}

List<String> roleExportSourceOrder(Iterable<String> sourceIds, String? primaryId) {
  final unique = sourceIds.toSet();
  return [if (primaryId != null && unique.remove(primaryId)) primaryId, ...unique];
}

/// Deterministic local merge and preview. No model call or external service.
RelayPortableRole composePortableRole(
  String proposedName,
  List<RelayRoleExportInput> inputs, {
  bool includeMemory = false,
}) {
  final name = safeRoleLabel(proposedName.trim());
  if (name.isEmpty || inputs.isEmpty || inputs.length > 20) throw const FormatException('请选择来源并填写人设名称。');
  final body = <String>[];
  final seen = <String>{};
  final pins = <String>{};
  final summaries = <String>[];
  for (final row in inputs) {
    final label = _copyText(row.label, 80);
    final payload = _copyText(row.definition, 5000);
    if (payload.isNotEmpty && seen.add(payload)) {
      body.add(inputs.length == 1 || label.isEmpty ? payload : '$label\n$payload');
    }
    if (!includeMemory) continue;
    for (final item in row.memory.pinned.take(12)) {
      final cleaned = _copyText(item, 320);
      if (cleaned.isNotEmpty && pins.length < 40) pins.add(cleaned);
    }
    final summary = _copyText(row.memory.summary, 1300);
    if (summary.isNotEmpty && !summaries.contains(summary)) summaries.add(summary);
  }
  if (body.isEmpty) throw const FormatException('所选会话没有可导出的人设资料。');
  return RelayPortableRole(
    persona: RelayRolePersona(name: name, persona: _copyText(body.join('\n\n'), 32000)),
    memory: includeMemory
        ? RelayRoleMemory(pinned: pins.toList(), summary: _copyText(summaries.join('\n\n'), 6000))
        : const RelayRoleMemory(),
  );
}

Future<RelayRoleExportInput> collectTavernRole(
  Tavern tavern,
  TavernChatSummary chat, {
  required bool includeMemory,
}) async {
  final id = RelayRoleIo.tavernScope(chat.id);
  final role = await RelayRoleIo.loadEffectivePersona(id);
  final fields = role.text.trim().isEmpty ? await tavern.characterFields(chat.characterId) : null;
  final text = role.text.trim().isNotEmpty
      ? role.text
      : [
          for (final key in ['description', 'personality', 'scenario'])
            if (fields?[key] case final String value when value.trim().isNotEmpty) value.trim(),
        ].join('\n');
  final label = role.name.isEmpty ? chat.title : role.name;
  if (!includeMemory) return RelayRoleExportInput(label: label, definition: text);
  // Only the selected session may contribute notes or excerpts.
  final notes = await RelayRoleIo.loadSessionMemory(id);
  final visible = [
    for (final m in await tavern.path(chat.id, limit: 8))
      if (!m.hidden && (m.role == TavernRole.user || m.role == TavernRole.character)) _copyText(m.text, 280),
  ].where((line) => line.isNotEmpty);
  return RelayRoleExportInput(
    label: label,
    definition: text,
    memory: RelayRoleMemory(pinned: [...notes.pinned, ...visible], summary: notes.summary),
  );
}

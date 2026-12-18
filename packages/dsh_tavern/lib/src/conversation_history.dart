import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'api.dart';

/// Portable, text-only local history. No settings, runtime state, scripts, tool
/// data, hidden reasoning, credentials, media URLs, or account records.
const tavernHistoryMaxBytes = 16 * 1024 * 1024;
const _format = 'dsh_relay_tavern_history';
const _maxChats = 600;
const _maxMessages = 75000;

final _idPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
final _digestPattern = RegExp(r'^[a-f0-9]{64}$');
String _hash(Object value) => crypto.sha256.convert(utf8.encode(jsonEncode(value))).toString();

Never _invalid() => throw const FormatException('Invalid Tavern history archive.');
Map<String, Object?> _object(Object? value, Set<String> keys) {
  if (value is! Map<String, Object?> || value.length != keys.length || !value.keys.every(keys.contains)) {
    _invalid();
  }
  return value;
}

String _string(Object? value, int limit) {
  if (value is! String || value.length > limit || value.contains('\u0000')) _invalid();
  return value;
}

int? _index(Object? value, int count) {
  if (value == null) return null;
  if (value is! int || value < 0 || value >= count) _invalid();
  return value;
}

DateTime _date(Object? value) {
  final date = DateTime.tryParse(_string(value, 40));
  if (date == null || !date.isUtc || date.year < 1970 || date.year > 2200) _invalid();
  return date;
}

final class TavernHistoryMessage {
  const TavernHistoryMessage({
    required this.role,
    required this.speaker,
    required this.text,
    required this.at,
    required this.hidden,
    this.parent,
    this.selectedChild,
  });

  final TavernRole role;
  final String speaker;
  final String text;
  final DateTime at;
  final bool hidden;

  /// Indices in the record only; never used as filesystem or external IDs.
  final int? parent;
  final int? selectedChild;

  Map<String, Object?> toJson() => {
    'role': role.name,
    'speaker': speaker,
    'text': text,
    'at': at.toUtc().toIso8601String(),
    'hidden': hidden,
    'parent': parent,
    'selectedChild': selectedChild,
  };

  factory TavernHistoryMessage.parse(Object? value, int total, int position) {
    final o = _object(value, {'role', 'speaker', 'text', 'at', 'hidden', 'parent', 'selectedChild'});
    TavernRole? role;
    for (final entry in TavernRole.values) {
      if (entry.name == o['role']) role = entry;
    }
    final hidden = o['hidden'];
    if (role == null || role == TavernRole.system || hidden != false) _invalid();
    return TavernHistoryMessage(
      role: role,
      speaker: _string(o['speaker'], 1000),
      text: _string(o['text'], 512 * 1024),
      at: _date(o['at']),
      hidden: false,
      parent: _index(o['parent'], position),
      selectedChild: _index(o['selectedChild'], total),
    );
  }
}

final class TavernHistoryChat {
  TavernHistoryChat({
    required this.sourceId,
    required this.title,
    required this.characterLabel,
    required this.createdAt,
    required this.updatedAt,
    required this.selectedRoot,
    required List<TavernHistoryMessage> messages,
  }) : messages = List.unmodifiable(messages);

  final String sourceId;
  final String title;
  final String characterLabel;
  final DateTime createdAt;
  final DateTime updatedAt;
  final int? selectedRoot;
  final List<TavernHistoryMessage> messages;

  late final String contentDigest = _hash({
    'title': title,
    'character': characterLabel,
    'root': selectedRoot,
    'messages': messages.map((m) => m.toJson()).toList(),
  });

  String get identity => '$sourceId:$contentDigest';

  Map<String, Object?> toJson() => {
    'id': sourceId,
    'title': title,
    'character': characterLabel,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'root': selectedRoot,
    'messages': messages.map((m) => m.toJson()).toList(),
  };

  factory TavernHistoryChat.parse(Object? value, int nodeBudget) {
    final o = _object(value, {'id', 'title', 'character', 'createdAt', 'updatedAt', 'root', 'messages'});
    final id = _string(o['id'], 128);
    if (!_idPattern.hasMatch(id)) _invalid();
    final raw = o['messages'];
    if (raw is! List || raw.length > nodeBudget) _invalid();
    final nodes = <TavernHistoryMessage>[
      for (var i = 0; i < raw.length; i++) TavernHistoryMessage.parse(raw[i], raw.length, i),
    ];
    final root = _index(o['root'], raw.length);
    if (root != null && nodes[root].parent != null) _invalid();
    for (var i = 0; i < nodes.length; i++) {
      if (nodes[i].selectedChild case final child?) {
        if (nodes[child].parent != i) _invalid();
      }
    }
    return TavernHistoryChat(
      sourceId: id,
      title: _string(o['title'], 1000),
      characterLabel: _string(o['character'], 1000),
      createdAt: _date(o['createdAt']),
      updatedAt: _date(o['updatedAt']),
      selectedRoot: root,
      messages: nodes,
    );
  }
}

final class TavernHistoryArchive {
  TavernHistoryArchive({required this.createdAt, required List<TavernHistoryChat> chats})
    : chats = List.unmodifiable(chats);

  final DateTime createdAt;
  final List<TavernHistoryChat> chats;
  int get messageCount => chats.fold(0, (count, chat) => count + chat.messages.length);

  List<Object> _rows() {
    final ordered = chats.toList()..sort((a, b) => a.identity.compareTo(b.identity));
    return [for (final chat in ordered) chat.toJson()];
  }

  /// Includes original timestamps but not the file's export time, so reopening
  /// an unchanged chat library doesn't create piles of duplicate backups.
  late final String digest = _hash(_rows());

  Uint8List encode() {
    final output = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'format': _format,
          'version': 1,
          'createdAt': createdAt.toUtc().toIso8601String(),
          'digest': digest,
          'chats': _rows(),
        }),
      ),
    );
    if (output.length > tavernHistoryMaxBytes || chats.length > _maxChats || messageCount > _maxMessages) {
      throw const FormatException('History archive exceeds its size limits.');
    }
    // The same validation applies to generated and imported files. Do not
    // publish an archive that a later installation cannot read.
    TavernHistoryArchive.decode(output);
    return output;
  }

  factory TavernHistoryArchive.decode(Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > tavernHistoryMaxBytes) _invalid();
    final o = _object(jsonDecode(utf8.decode(bytes)), {'format', 'version', 'createdAt', 'digest', 'chats'});
    final digest = _string(o['digest'], 64);
    final raw = o['chats'];
    if (o['format'] != _format ||
        o['version'] != 1 ||
        !_digestPattern.hasMatch(digest) ||
        raw is! List ||
        raw.length > _maxChats) {
      _invalid();
    }
    final result = <TavernHistoryChat>[];
    final identities = <String>{};
    var total = 0;
    for (final item in raw) {
      final chat = TavernHistoryChat.parse(item, _maxMessages - total);
      total += chat.messages.length;
      if (!identities.add(chat.identity)) _invalid();
      result.add(chat);
    }
    final archive = TavernHistoryArchive(createdAt: _date(o['createdAt']), chats: result);
    if (archive.digest != digest) _invalid();
    return archive;
  }
}

/// Inspection and actual merge share the same dedup planning: a changed copy
/// of the same source is retained alongside the original, never overwritten.
final class TavernHistoryMerge {
  const TavernHistoryMerge({required this.added, required this.duplicates, required this.conflicts});
  final int added;
  final int duplicates;
  final int conflicts;
}

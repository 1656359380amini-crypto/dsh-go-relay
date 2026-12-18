import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'relay_role_export.dart';
import 'relay_role_io.dart';

final class PresentedRelayRole {
  const PresentedRelayRole(this.persona, this.filename, this.source);
  final RelayRolePersona persona;
  final String filename;
  final RelayRoleSource source;
  String get display => filename.isEmpty ? persona.name : filename;
}

class RelayRoleManagement {
  static final changed = StreamController<void>.broadcast();
  static String _labelKey(String? scope) => 'relay_role_source_name_v1_${scope ?? 'global'}';

  static Future<PresentedRelayRole> load(String? chatId) async {
    final scope = chatId == null ? null : RelayRoleIo.tavernScope(chatId);
    final prefs = await SharedPreferences.getInstance();
    if (scope != null) {
      final local = await RelayRoleIo.loadSessionRole(scope);
      if (local != null && !local.isEmpty) {
        return PresentedRelayRole(
          local,
          safeRoleLabel(prefs.getString(_labelKey(scope)) ?? ''),
          RelayRoleSource.session,
        );
      }
    }
    final global = await RelayRoleIo.loadGlobalPersona();
    if (global != null && !global.isEmpty) {
      return PresentedRelayRole(global, safeRoleLabel(prefs.getString(_labelKey(null)) ?? ''), RelayRoleSource.global);
    }
    return const PresentedRelayRole(RelayRolePersona(), '', RelayRoleSource.none);
  }

  static Future<void> apply({
    required String? chatId,
    required String filename,
    required RelayRoleExportDoc doc,
  }) async {
    final local = chatId == null ? null : RelayRoleIo.tavernScope(chatId);
    if (doc.persona.isEmpty) throw const FormatException('文件没有可用的人设。');
    if (local == null) {
      await RelayRoleIo.saveGlobalPersona(doc.persona);
      await RelayRoleIo.saveGlobalMemory(doc.memory);
    } else {
      await RelayRoleIo.saveSessionRole(local, doc.persona);
      await RelayRoleIo.saveSessionMemory(local, doc.memory);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_labelKey(local), safeRoleLabel(filename));
    changed.add(null);
  }

  static Future<void> clearPersona(String? chatId) async {
    final prefs = await SharedPreferences.getInstance();
    if (chatId == null) {
      await prefs.remove(kRelayRoleGlobalPersonaKey);
      await prefs.remove(_labelKey(null));
    } else {
      final scope = RelayRoleIo.tavernScope(chatId);
      await RelayRoleIo.removeSessionRole(scope);
      await prefs.remove(_labelKey(scope));
    }
    changed.add(null);
  }
}

final presentedRelayRoleProvider = StreamProvider.autoDispose.family<PresentedRelayRole, String?>((ref, chatId) async* {
  yield await RelayRoleManagement.load(chatId);
  await for (final _ in RelayRoleManagement.changed.stream) {
    yield await RelayRoleManagement.load(chatId);
  }
});

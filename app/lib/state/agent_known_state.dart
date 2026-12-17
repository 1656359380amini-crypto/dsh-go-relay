// The agents the active Host was last seen to have, kept on the phone. The
// places that only name them (the drawer's engine bar) read this instead of
// asking the Host: asking detects every agent again, and detecting an ACP
// agent starts it.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'hosts_state.dart';

@immutable
class KnownAgent {
  const KnownAgent({required this.id, required this.label, this.signInMissing = false});

  final String id;
  final String label;
  final bool signInMissing;

  @override
  bool operator ==(Object other) =>
      other is KnownAgent && other.id == id && other.label == label && other.signInMissing == signInMissing;

  @override
  int get hashCode => Object.hash(id, label, signInMissing);
}

/// The installed agents of the active Host, as of the last detection.
class KnownAgents extends Notifier<List<KnownAgent>> {
  late HostRef _host;

  static String _key(HostRef host) => 'agent_known.${host.kind.name}.${host.id}';

  @override
  List<KnownAgent> build() {
    final host = _host = ref.watch(activeHostProvider);
    // Relay 锁版（2026-12-18）：只跑 DSH，外部 Agent 全删；顺手清掉旧版本留在手机上的记录。
    unawaited(() async {
      try {
        await (await SharedPreferences.getInstance()).remove(_key(host));
      } catch (_) {}
    }());
    return const [];
  }

  /// Relay 锁版：不再记忆任何外部 Agent。
  void keep(List<AgentBackendInfo> backends) {}
}

final knownAgentsProvider = NotifierProvider<KnownAgents, List<KnownAgent>>(KnownAgents.new);

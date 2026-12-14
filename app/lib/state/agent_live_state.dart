// Ending agent sessions that run on the active Host. A session's process
// starts only when a chat needs it and stops when it idles there; this is the
// person stopping it themselves.

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_backend_state.dart';
import 'connection_state.dart';

/// Ends the sessions [keys] on the Host (each one's process stops; what was
/// said stays, and a later message picks it up again). Null when all ended,
/// else the first failure in a line.
Future<String?> endAgentSessions(WidgetRef ref, Iterable<String> keys) async {
  final connection = ref.read(activeConnectionProvider).value;
  if (connection == null) return '';
  final channel = connection.client.openAgentChannel();
  String? failure;
  try {
    for (final key in keys) {
      try {
        await channel.close(key);
      } on DshRemoteException catch (error) {
        // Already gone is what was asked for.
        if (error.code != 'agent-backends/not-live') failure ??= error.message;
      } on DshException catch (error) {
        failure ??= error.message;
      }
    }
  } finally {
    unawaited(channel.dispose());
  }
  ref.read(agentBackendsRefreshProvider.notifier).refresh();
  return failure;
}

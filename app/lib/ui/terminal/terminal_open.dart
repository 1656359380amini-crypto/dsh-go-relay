// Opening the terminal from anywhere, the same way: from a DSH chat, an
// external agent's chat, or a place that shows a command to run on the Host.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/sessions_state.dart';
import 'terminal_page.dart';

/// [path] as one word for a POSIX shell.
String shellQuoted(String path) => "'${path.replaceAll("'", r"'\''")}'";

/// Opens the terminal: in [cwd] when given, with [command] typed but not run
/// (the person presses Enter). The engine's terminals each belong to a DSH
/// chat, so outside one ([sessionId] null) it is the DSH chat last open on
/// this Host, or a new one.
Future<void> openTerminal(
  BuildContext context,
  WidgetRef ref, {
  String? sessionId,
  String? cwd,
  String? command,
}) async {
  final navigator = Navigator.of(context);
  final messenger = ScaffoldMessenger.maybeOf(context);
  var owner = sessionId ?? ref.read(currentSessionProvider);
  if (owner == null) {
    try {
      owner = await ref.read(sessionsProvider.notifier).create();
    } catch (_) {
      messenger?.showSnackBar(SnackBar(content: Text(appL10n.terminalOpenFailed)));
      return;
    }
  }
  if (!navigator.mounted) return;
  final input = [
    if (cwd != null && cwd.isNotEmpty) 'cd ${shellQuoted(cwd)}\n',
    if (command != null && command.isNotEmpty) command,
  ].join();
  unawaited(navigator.push(TerminalPage.route(owner, input: input.isEmpty ? null : input)));
}

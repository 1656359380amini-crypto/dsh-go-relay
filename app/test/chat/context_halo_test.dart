// The context's ring round the composer's key: no room of its own, details
// from the stop key, and the send menu of a draft while nothing runs.

import 'package:dsh_app/ui/chat/composer.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/chat/widgets/context_halo.dart';
import 'package:dsh_app/ui/chat/widgets/send_mode.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

Widget _composer({required bool running, double? fraction, VoidCallback? onContext, VoidCallback? onOptions}) =>
    testApp(
      Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: Composer(
            controller: TextEditingController(text: running ? '' : '继续'),
            connected: true,
            running: running,
            onSend: () {},
            onStop: () {},
            leading: AttachButton(onPressed: () {}),
            contextFraction: fraction,
            onContext: onContext,
            onSendOptions: onOptions,
          ),
        ),
      ),
    );

void main() {
  setUpAll(loadTestFonts);

  testWidgets('the ring takes no room and stays inside the glass', (tester) async {
    usePhoneView(tester);
    await tester.pumpWidget(_composer(running: false));
    await tester.pumpAndSettle();
    final before = (tester.getRect(find.byType(TextField)), tester.getRect(find.byIcon(AppIcons.send)));
    await tester.pumpWidget(_composer(running: false, fraction: 0.4));
    await tester.pumpAndSettle();
    expect((tester.getRect(find.byType(TextField)), tester.getRect(find.byIcon(AppIcons.send))), before);
    final ring = tester.getRect(find.byType(ContextHalo)).inflate(ContextHalo.reach);
    final glass = tester.getRect(find.byType(Composer));
    expect(glass.expandToInclude(ring), glass);
  });

  testWidgets('holding the stop key opens the context; holding send with a draft opens the menu', (tester) async {
    usePhoneView(tester);
    var context = 0, options = 0;
    await tester.pumpWidget(
      _composer(running: true, fraction: 0.4, onContext: () => context++, onOptions: () => options++),
    );
    await tester.pumpAndSettle();
    await tester.longPress(find.byIcon(AppIcons.stopGenerating));
    expect((context, options), (1, 0));
    await tester.pumpWidget(
      _composer(running: false, fraction: 0.4, onContext: () => context++, onOptions: () => options++),
    );
    await tester.pumpAndSettle();
    await tester.longPress(find.byIcon(AppIcons.send));
    expect((context, options), (1, 1));
  });

  testWidgets('the menu without a running turn: keep talking, and the context', (tester) async {
    usePhoneView(tester);
    final picked = <String>[];
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: SendModeToolbar(
            onPick: (mode) => picked.add(mode.name),
            modes: const {},
            extras: (
              onDictate: () => picked.add('dictate'),
              contextFraction: 0.34,
              onContext: () => picked.add('context'),
            ),
          ),
        ),
      ),
    );
    expect(find.text('插话'), findsNothing);
    await tester.tap(find.text('接着说'));
    await tester.tap(find.text('上下文 34%'));
    expect(picked, ['dictate', 'context']);
  });
}

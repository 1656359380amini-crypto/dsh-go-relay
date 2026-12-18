import 'package:dsh_app/relay/relay_force_update.dart';
import 'package:dsh_app/relay/relay_release_policy.dart';
import 'package:dsh_app/relay/relay_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('strictly newer verified build code only', () {
    expect(isRelayUpgradeBuild(installedCode: 1218, archiveCode: 1219), isTrue);
    expect(isRelayUpgradeBuild(installedCode: 1218, archiveCode: 1218), isFalse);
    expect(isRelayUpgradeBuild(installedCode: 1218, archiveCode: 1217), isFalse);
    expect(isRelayUpgradeBuild(installedCode: 1218, archiveCode: null), isFalse);
  });

  testWidgets('explicit release withdrawal dismisses a previously forced update', (tester) async {
    final offered = RelayForcedUpdateInfo.tryParse({
      'ok': true,
      'hasUpdate': true,
      'forceUpdate': true,
      'latestVersion': '2.2.0',
    })!;
    final withdrawn = RelayForcedUpdateInfo.tryParse({'ok': true, 'hasUpdate': false}, includeNoUpdate: true)!;
    expect(withdrawn.forceUpdate, isFalse);
    var checks = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showRelayUpdateDialog(
                context,
                offered,
                checkAgain: () async {
                  checks++;
                  return withdrawn;
                },
              ),
              child: const Text('open update'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open update'));
    await tester.pumpAndSettle();
    expect(find.byType(RelayUpdateDialog), findsOneWidget);
    await tester.tap(find.text('重新检查更新'));
    await tester.pumpAndSettle();
    expect(find.byType(RelayUpdateDialog), findsNothing);
    expect(checks, 1);
  });
}

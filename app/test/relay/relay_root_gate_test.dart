import 'dart:async';

import 'package:dsh_app/relay/relay_key_login_page.dart';
import 'package:dsh_app/relay/relay_service.dart';
import 'package:dsh_app/relay/relay_session.dart';
import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/shell/root_gate.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../safe_mode/support.dart';
import '../shell/golden_harness.dart';

final _fixtureKey = 'sk-relay-${List.filled(48, 'c').join()}';
final _account = RelayAccountInfo.fromJson({'userId': 10, 'tokenId': 20, 'balanceUsd': 0});

class _ProtectedHome extends StatelessWidget {
  const _ProtectedHome();

  @override
  Widget build(BuildContext context) => Scaffold(
    body: GestureDetector(
      onTap: () =>
          Navigator.of(context)
              .push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('protected detail')))),
      child: const Text('protected home'),
    ),
  );
}

Future<ProviderContainer> start(
  WidgetTester tester,
  String key,
  Future<RelayAccountInfo> Function(String) probe,
) async {
  usePhoneSurface(tester);
  final runtime = RecordingRuntime(
    const LocalRuntimeState(
      loaded: true,
      status: RuntimeStatus(phase: RuntimePhase.installed, installedVersion: 'fixture', bundledVersion: 'fixture'),
    ),
  );
  await tester.pumpWidget(
    goldenApp(
      home: const RootGate(home: _ProtectedHome()),
      brightness: Brightness.light,
      animations: true,
      overrides: [
        localRuntimeProvider.overrideWith(() => runtime),
        settingsProvider.overrideWith(
          () => FakeSettings(AppSettings(loaded: true, apiKey: key, autoStartLocal: false)),
        ),
        relaySessionProbeProvider.overrideWithValue(probe),
      ],
    ),
  );
  await tester.pump();
  return ProviderScope.containerOf(tester.element(find.byType(RootGate)));
}

void main() {
  testWidgets('a fresh installation shows the login page, not the protected shell', (tester) async {
    var probes = 0;
    await start(tester, '', (_) async {
      probes++;
      return _account;
    });
    expect(find.byType(RelayKeyLoginPage), findsOneWidget);
    expect(find.text('protected home'), findsNothing);
    expect(probes, 0);
  });

  testWidgets('cold start waits for station proof; a retired session removes the protected route', (tester) async {
    final verification = Completer<RelayAccountInfo>();
    final c = await start(tester, _fixtureKey, (_) => verification.future);
    expect(c.read(relaySessionProvider).phase, RelaySessionPhase.checking);
    expect(find.text('protected home'), findsNothing);
    verification.complete(_account);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('protected home'), findsOneWidget);
    await tester.tap(find.text('protected home'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('protected detail'), findsOneWidget);
    c.read(relaySessionProvider.notifier).reject(_fixtureKey);
    await tester.pumpAndSettle();
    expect(find.byType(RelayKeyLoginPage), findsOneWidget);
    expect(find.text('protected home'), findsNothing);
    expect(find.text('protected detail'), findsNothing);
  });
}

import 'dart:async';

import 'package:dsh_app/relay/relay_engine_binding_queue.dart';
import 'package:dsh_app/relay/relay_service.dart';
import 'package:dsh_app/relay/relay_session.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final _key = 'sk-relay-${List.filled(48, 'b').join()}';
final _next = 'sk-relay-${List.filled(48, 'd').join()}';
final _account = RelayAccountInfo.fromJson({'userId': 10, 'tokenId': 20, 'balanceUsd': 0});

class _Settings extends SettingsController {
  _Settings(this.saved);
  final String saved;

  @override
  AppSettings build() => AppSettings(loaded: true, apiKey: saved);

  @override
  Future<void> setApiKey(String key) async => state = state.copyWith(apiKey: key);
}

Future<void> settle() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

ProviderContainer create(String key, Future<RelayAccountInfo> Function(String) probe) {
  final c = ProviderContainer(
    overrides: [
      settingsProvider.overrideWith(() => _Settings(key)),
      relaySessionProbeProvider.overrideWithValue(probe),
    ],
  );
  addTearDown(c.dispose);
  c.read(relaySessionProvider);
  return c;
}

void main() {
  test('restored arbitrary prefs do not authenticate; approved client key with zero balance does', () async {
    var calls = 0;
    final c = create('unrelated legacy setting', (key) async {
      calls++;
      expect(key, _key);
      return _account;
    });
    await settle();
    expect(c.read(activeRelayKeyProvider), isEmpty);
    expect(c.read(relaySessionProvider).phase, RelaySessionPhase.locked);
    expect(calls, 0);
    expect(await c.read(relaySessionProvider.notifier).login(_key), isTrue);
    expect(c.read(activeRelayKeyProvider), _key);
    expect(c.read(relaySessionProvider).account?.balanceUsd, 0);
  });

  test('restored key is not accepted from shape alone, even before backend failure resolves', () async {
    final answer = Completer<RelayAccountInfo>();
    final c = create(_key, (_) => answer.future);
    await settle();
    expect(c.read(relaySessionProvider).phase, RelaySessionPhase.checking);
    expect(c.read(activeRelayKeyProvider), isEmpty);
    answer.completeError(const RelayKeyDenied());
    await settle();
    expect(c.read(relaySessionProvider).phase, RelaySessionPhase.locked);
    expect(c.read(activeRelayKeyProvider), isEmpty);
  });

  test('temporary offline during active session retains that session; actual revocation locks it', () async {
    var deny = false;
    var offline = false;
    final c = create(_key, (_) async {
      if (deny) throw const RelayKeyDenied();
      if (offline) throw TimeoutException('fixture timeout');
      return _account;
    });
    await settle();
    final s = c.read(relaySessionProvider.notifier);
    expect(c.read(activeRelayKeyProvider), _key);
    offline = true;
    await s.refresh(force: true);
    expect(c.read(activeRelayKeyProvider), _key);
    deny = true;
    await s.refresh(force: true);
    expect(c.read(activeRelayKeyProvider), isEmpty);
  });

  test('a late successful replacement cannot reopen a signed-out session', () async {
    final answer = Completer<RelayAccountInfo>();
    final c = create(_key, (key) => key == _next ? answer.future : Future.value(_account));
    await settle();
    final s = c.read(relaySessionProvider.notifier);
    final attempt = s.login(_next);
    await s.logout();
    answer.complete(_account);
    expect(await attempt, isFalse);
    expect(c.read(activeRelayKeyProvider), isEmpty);
    expect(c.read(settingsProvider).apiKey, isEmpty);
  });

  test('serialized host binding retires pending work before sign-out cleanup', () async {
    final queue = RelayEngineBindingQueue();
    final started = Completer<void>(), continueBinding = Completer<void>();
    final writes = <String>[];
    final bind = queue.replace((current) async {
      started.complete();
      await continueBinding.future;
      if (current()) writes.add('late credential write');
    });
    await started.future;
    final clear = queue.replace((current) async {
      if (current()) writes.add('clear');
    });
    continueBinding.complete();
    await Future.wait([bind, clear]);
    expect(writes, ['clear']);
  });
}

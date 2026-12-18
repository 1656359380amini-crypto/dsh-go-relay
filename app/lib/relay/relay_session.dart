import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/settings_state.dart';
import 'relay_service.dart';

enum RelaySessionPhase { checking, locked, ready, unavailable }

final class RelaySession {
  const RelaySession(this.phase, {this.account, this.key = '', this.verifiedAt});

  final RelaySessionPhase phase;
  final RelayAccountInfo? account;
  final String key;
  final DateTime? verifiedAt;

  bool get isReady => phase == RelaySessionPhase.ready && account != null && key.isNotEmpty;
}

final relaySessionProbeProvider = Provider<Future<RelayAccountInfo> Function(String)>((ref) => RelayService.verifyKey);
final relaySessionClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

final relaySessionProvider = NotifierProvider<RelaySessionController, RelaySession>(RelaySessionController.new);

final activeRelayKeyProvider = Provider<String>((ref) {
  final saved = ref.watch(settingsProvider.select((s) => s.apiKey.trim()));
  final session = ref.watch(relaySessionProvider);
  return session.isReady && session.key == saved ? saved : '';
});

/// A syntax check is not authentication. Only the station's client-only /me
/// response admits a session. A different key, sign-out or revocation retires
/// the current generation before any older asynchronous probe can adopt it.
class RelaySessionController extends Notifier<RelaySession> {
  int _generation = 0;
  String? _writing;
  String? _probing;

  @override
  RelaySession build() {
    ref.listen(settingsProvider.select((s) => (s.loaded, s.apiKey.trim())), (previous, next) {
      if (next.$1 && next.$2 == _writing) return;
      unawaited(refresh(force: true));
    });
    Future.microtask(() async {
      if (ref.mounted) await refresh(force: true);
    });
    return const RelaySession(RelaySessionPhase.checking);
  }

  void _set(RelaySession next) {
    state = next;
    ref.read(relayStationAccountProvider.notifier).setAccount(next.account);
  }

  Future<void> refresh({bool force = false}) async {
    final settings = ref.read(settingsProvider);
    if (!settings.loaded) return;
    final key = settings.apiKey.trim();
    if (!RelayService.isStationKey(key)) {
      _generation++;
      _probing = null;
      _set(const RelaySession(RelaySessionPhase.locked));
      return;
    }
    if (_probing == key || _writing == key) return;
    final clock = ref.read(relaySessionClockProvider);
    final old = state;
    final wasReady = old.isReady && old.key == key;
    if (!force && wasReady && clock().difference(old.verifiedAt!) < const Duration(minutes: 2)) return;
    final generation = ++_generation;
    _probing = key;
    if (!wasReady) _set(const RelaySession(RelaySessionPhase.checking));
    try {
      final account = await ref.read(relaySessionProbeProvider)(key);
      if (_current(generation) && _stillSaved(key)) {
        _set(RelaySession(RelaySessionPhase.ready, key: key, account: account, verifiedAt: clock()));
      }
    } on RelayKeyDenied {
      if (_current(generation) && _stillSaved(key)) _set(const RelaySession(RelaySessionPhase.locked));
    } catch (_) {
      if (_current(generation) && _stillSaved(key) && !wasReady) {
        _set(const RelaySession(RelaySessionPhase.unavailable));
      }
    } finally {
      if (_current(generation)) _probing = null;
    }
  }

  bool _current(int generation) => ref.mounted && generation == _generation;
  bool _stillSaved(String key) => ref.read(settingsProvider).apiKey.trim() == key;

  Future<bool> login(String raw) async {
    final key = raw.trim();
    if (!RelayService.isStationKey(key)) throw const RelayKeyDenied();
    final generation = ++_generation;
    _probing = null;
    _writing = key;
    try {
      final account = await ref.read(relaySessionProbeProvider)(key);
      if (!_current(generation)) return false;
      await ref.read(settingsProvider.notifier).setApiKey(key);
      if (!_current(generation) || !_stillSaved(key)) return false;
      _set(
        RelaySession(
          RelaySessionPhase.ready,
          key: key,
          account: account,
          verifiedAt: ref.read(relaySessionClockProvider)(),
        ),
      );
      return true;
    } finally {
      if (_current(generation)) _writing = null;
    }
  }

  void reject(String key) {
    if (key.isEmpty || state.key != key || !_stillSaved(key)) return;
    _generation++;
    _probing = null;
    _writing = null;
    _set(const RelaySession(RelaySessionPhase.locked));
  }

  Future<void> logout() async {
    _generation++;
    _probing = null;
    _writing = null;
    _set(const RelaySession(RelaySessionPhase.locked));
    await ref.read(settingsProvider.notifier).setApiKey('');
  }
}

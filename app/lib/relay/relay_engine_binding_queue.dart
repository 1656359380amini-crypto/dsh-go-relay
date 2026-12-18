import 'dart:async';

/// The host has one credential slot. Prior slow writes cannot finish after a
/// newer logout/rebind operation and resurrect its old account.
class RelayEngineBindingQueue {
  Future<void> _tail = Future.value();
  int _revision = 0;

  Future<void> replace(Future<void> Function(bool Function() current) run) {
    final version = ++_revision;
    bool current() => _revision == version;
    final next = _tail.then((_) async {
      if (current()) await run(current);
    });
    _tail = next.catchError((_) {});
    return next;
  }

  void retire() => _revision++;
}

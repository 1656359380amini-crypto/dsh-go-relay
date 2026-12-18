import 'dart:async';
import 'dart:math';

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../tavern/deferred_tavern.dart';
import '../tavern/tavern_provider.dart';
import 'relay_local_documents.dart';
import 'relay_session.dart';

class RelayHistoryScan {
  const RelayHistoryScan({this.latest, this.unreadable = 0, this.restored = 0, this.needsReview = false});

  final TavernHistoryArchive? latest;
  final int unreadable;
  final int restored;
  final bool needsReview;
}

abstract interface class RelayHistorySource {
  Stream<List<TavernChatSummary>> watch();
  Future<TavernHistoryArchive> snapshot();
  Future<TavernHistoryMerge> preview(TavernHistoryArchive archive);
  Future<TavernHistoryMerge> restore(TavernHistoryArchive archive);
}

final relayHistorySourceProvider = Provider<RelayHistorySource>((ref) => _AppHistorySource(ref.read(tavernProvider)));

class _AppHistorySource implements RelayHistorySource {
  const _AppHistorySource(this.tavern);
  final Tavern tavern;

  Future<TavernEngine> _engine() async {
    final view = tavern;
    if (view is TavernEngine) return view;
    if (view is DeferredTavern) return view.localHistoryEngine();
    throw UnsupportedError('Local Tavern history unavailable.');
  }

  @override
  Stream<List<TavernChatSummary>> watch() => tavern.watchChats();

  @override
  Future<TavernHistoryArchive> snapshot() async => (await _engine()).exportConversationHistory();

  @override
  Future<TavernHistoryMerge> preview(TavernHistoryArchive archive) async =>
      (await _engine()).previewConversationHistory(archive);

  @override
  Future<TavernHistoryMerge> restore(TavernHistoryArchive archive) async =>
      (await _engine()).restoreConversationHistory(archive);
}

final relayHistoryProvider = Provider.autoDispose<RelayHistoryCoordinator>((ref) {
  final owner = ref.watch(activeRelayKeyProvider);
  final coordinator = RelayHistoryCoordinator(
    documents: ref.read(relayLocalDocumentsProvider),
    source: () => ref.read(relayHistorySourceProvider),
    allowed: () => ref.mounted && owner.isNotEmpty && ref.read(activeRelayKeyProvider) == owner,
  );
  ref.onDispose(coordinator.dispose);
  return coordinator;
});

/// Scope and grant are checked before the local store opens and before a
/// restore/write. This service has no network carrier or wallet dependencies.
class RelayHistoryCoordinator {
  RelayHistoryCoordinator({
    required this.documents,
    required this.source,
    bool Function()? allowed,
    DateTime Function()? now,
  }) : allowed = allowed ?? _yes,
       now = now ?? DateTime.now;

  static bool _yes() => true;
  static final _suffix = Random.secure();
  static const _promptPref = 'relay_tavern_history_prompt_v1';

  final RelayLocalDocuments documents;
  final RelayHistorySource Function() source;
  final bool Function() allowed;
  final DateTime Function() now;
  final folder = ValueNotifier(RelayFolderStatus.checking);
  final scan = ValueNotifier(const RelayHistoryScan());
  final busy = ValueNotifier(false);
  final error = ValueNotifier<String?>(null);

  String? _lastDigest;
  bool _disposed = false;
  DateTime? _lastWrite;
  StreamSubscription<List<TavernChatSummary>>? _changes;
  Timer? _pendingWrite;
  bool get _enabled => !_disposed && allowed();

  Future<T?> _run<T>(Future<T> Function() action) async {
    if (!_enabled || busy.value) return null;
    busy.value = true;
    error.value = null;
    try {
      return await action();
    } on PlatformException catch (e) {
      if (_enabled) {
        if (e.code == 'permission') {
          _forgetScannedArchive();
          folder.value = RelayFolderStatus.lost;
          _stopWatching();
        }
        error.value = e.code == 'local-only' ? '请选择「手机存储」里的文件或文件夹，不能选网盘。' : '未能读写本机目录，请检查授权或剩余空间。';
      }
    } on FormatException {
      if (_enabled) error.value = '文件已损坏、内容不支持或超过 16 MB。未修改现有记录。';
    } catch (_) {
      if (_enabled) error.value = '本地记录操作没有完成。现有记录未被覆盖。';
    } finally {
      if (!_disposed) busy.value = false;
    }
    return null;
  }

  Future<void> refresh({bool force = false}) async {
    await _run(() async {
      final current = await documents.status();
      if (!_enabled) return;
      final previous = folder.value;
      folder.value = current;
      if (current != RelayFolderStatus.ready) {
        _forgetScannedArchive();
        _stopWatching();
        return;
      }
      if (force || previous != current || _changes == null) {
        await _scanLatest(autoRestoreEmpty: true);
        if (_enabled) _watch();
      }
    });
  }

  Future<bool> choose() async =>
      await _run(() async {
        final chosen = await documents.chooseFolder();
        if (!chosen || !_enabled) return false;
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(_promptPref);
        if (!_enabled) return false;
        _stopWatching();
        _forgetScannedArchive();
        final status = await documents.status();
        if (!_enabled) return false;
        folder.value = status;
        if (status != RelayFolderStatus.ready) return false;
        await _scanLatest(autoRestoreEmpty: true);
        if (_enabled) _watch();
        return true;
      }) ??
      false;

  void _forgetScannedArchive() {
    _lastDigest = null;
    _lastWrite = null;
    scan.value = const RelayHistoryScan();
  }

  Future<bool> claimMissingNotice() async {
    if (!_enabled || (folder.value != RelayFolderStatus.missing && folder.value != RelayFolderStatus.lost)) {
      return false;
    }
    final state = folder.value.name;
    final prefs = await SharedPreferences.getInstance();
    if (!_enabled || folder.value.name != state || prefs.getString(_promptPref) == state) return false;
    await prefs.setString(_promptPref, state);
    return _enabled && folder.value.name == state;
  }

  Future<void> _scanLatest({required bool autoRestoreEmpty}) async {
    final names = await documents.listArchives();
    TavernHistoryArchive? latest;
    var unreadable = 0;
    for (final name in names.take(12)) {
      if (!_enabled) return;
      try {
        latest = await _decode(await documents.readArchive(name));
        break;
      } on FormatException {
        unreadable++;
      } on PlatformException catch (e) {
        // An unreadable individual file must not hide an earlier good backup.
        // A revoked or untrusted folder, however, invalidates the entire scan.
        if (e.code != 'document') rethrow;
        unreadable++;
      }
    }
    if (!_enabled) return;
    var restored = 0;
    var needsReview = false;
    if (latest != null && autoRestoreEmpty) {
      final local = await source().snapshot();
      if (!_enabled) return;
      if (local.chats.isEmpty && latest.chats.isNotEmpty) {
        // The user granted this on-device directory. Fresh installation only:
        // restore inert text with no account or runtime state. A populated
        // library gets a preview and must confirm additions/copies manually.
        final applied = await source().restore(latest);
        if (!_enabled) return;
        restored = applied.added + applied.conflicts;
      } else if (latest.chats.isNotEmpty && local.digest != latest.digest) {
        // Do not allow an initial auto-save to hide the offered snapshot
        // before the user reviews a different, already-populated directory.
        final plan = await source().preview(latest);
        if (!_enabled) return;
        needsReview = plan.added + plan.conflicts > 0;
      }
    }
    _lastDigest = latest?.digest;
    scan.value = RelayHistoryScan(latest: latest, unreadable: unreadable, restored: restored, needsReview: needsReview);
  }

  void _watch() {
    _changes ??= source().watch().listen((_) {
      if (!_enabled || folder.value != RelayFolderStatus.ready || scan.value.needsReview) return;
      _pendingWrite?.cancel();
      final since = _lastWrite == null ? const Duration(minutes: 1) : now().difference(_lastWrite!);
      final delay = since < const Duration(minutes: 1)
          ? const Duration(minutes: 1) - since
          : const Duration(seconds: 4);
      _pendingWrite = Timer(delay, () {
        if (_enabled && busy.value) {
          _pendingWrite = Timer(const Duration(seconds: 10), () => unawaited(save(background: true)));
        } else {
          unawaited(save(background: true));
        }
      });
    }, onError: (_) {});
  }

  void _stopWatching() {
    _pendingWrite?.cancel();
    unawaited(_changes?.cancel());
    _changes = null;
  }

  Future<bool> save({bool background = false}) async =>
      await _run(() async {
        if (background && scan.value.needsReview) return false;
        if (folder.value != RelayFolderStatus.ready || await documents.status() != RelayFolderStatus.ready) {
          if (_enabled) {
            _forgetScannedArchive();
            folder.value = RelayFolderStatus.lost;
            _stopWatching();
          }
          return false;
        }
        if (!_enabled) return false;
        final backup = await source().snapshot();
        if (!_enabled || backup.chats.isEmpty || backup.digest == _lastDigest) return false;
        final fixed = now().toUtc().toIso8601String().replaceAll(RegExp(r'[^0-9]'), '').substring(0, 17);
        final tail = _suffix.nextInt(0x100000000).toRadixString(16).padLeft(8, '0');
        final raw = await compute(_encode, backup);
        if (!_enabled) return false;
        final stored = await documents.writeArchive('dsh-tavern-history-v1-$fixed-$tail.json', raw);
        if (stored && _enabled) {
          _lastWrite = now();
          _lastDigest = backup.digest;
          scan.value = RelayHistoryScan(latest: backup);
        }
        return stored;
      }) ??
      false;

  Future<TavernHistoryArchive?> pickArchive() => _run<TavernHistoryArchive?>(() async {
    final raw = await documents.readSelectedArchive();
    return raw == null || !_enabled ? null : await _decode(raw);
  });

  Future<TavernHistoryMerge?> preview(TavernHistoryArchive archive) => _run(() => source().preview(archive));
  Future<TavernHistoryMerge?> apply(TavernHistoryArchive archive) async {
    final result = await _run(() => source().restore(archive));
    if (!_enabled || result == null || scan.value.latest?.digest != archive.digest) return result;
    final previous = scan.value;
    scan.value = RelayHistoryScan(
      latest: previous.latest,
      unreadable: previous.unreadable,
      restored: previous.restored,
    );
    if (folder.value == RelayFolderStatus.ready) unawaited(save(background: true));
    return result;
  }

  static Future<TavernHistoryArchive> _decode(Uint8List bytes) => compute(TavernHistoryArchive.decode, bytes);
  static Uint8List _encode(TavernHistoryArchive archive) => archive.encode();

  void dispose() {
    _disposed = true;
    _stopWatching();
    folder.dispose();
    scan.dispose();
    busy.dispose();
    error.dispose();
  }
}

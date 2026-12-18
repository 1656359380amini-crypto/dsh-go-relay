import 'dart:async';

import 'package:dsh_app/relay/relay_history.dart';
import 'package:dsh_app/relay/relay_local_documents.dart';
import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _at = DateTime.utc(2026, 12, 19);
TavernHistoryArchive fixture({bool empty = false, String title = 'local history'}) => TavernHistoryArchive(
  createdAt: _at,
  chats: [
    if (!empty)
      TavernHistoryChat(
        sourceId: 'local-chat-fixture',
        title: title,
        characterLabel: 'character',
        createdAt: _at,
        updatedAt: _at,
        selectedRoot: 0,
        messages: [
          TavernHistoryMessage(role: TavernRole.user, speaker: 'user', text: 'only local', at: _at, hidden: false),
        ],
      ),
  ],
);

class _Documents implements RelayLocalDocuments {
  RelayFolderStatus grant = RelayFolderStatus.missing;
  bool accepts = false;
  final contents = <String, Uint8List>{};
  final unreadable = <String>{};
  int versionWrites = 0;

  @override
  Future<RelayFolderStatus> status() async => grant;

  @override
  Future<bool> chooseFolder() async {
    if (accepts) grant = RelayFolderStatus.ready;
    return accepts;
  }

  @override
  Future<List<String>> listArchives() async => contents.keys.toList()..sort((a, b) => b.compareTo(a));

  @override
  Future<Uint8List> readArchive(String name) async {
    if (unreadable.contains(name)) throw PlatformException(code: 'document');
    return contents[name]!;
  }

  @override
  Future<bool> writeArchive(String name, Uint8List bytes) async {
    contents[name] = bytes;
    versionWrites++;
    return true;
  }

  @override
  Future<Uint8List?> readSelectedArchive() async => null;

  @override
  Future<bool> saveRoleDocument(String name, Uint8List bytes) async => false;
}

class _Source implements RelayHistorySource {
  TavernHistoryArchive current = fixture(empty: true);
  int restoreCalls = 0;

  @override
  Stream<List<TavernChatSummary>> watch() => const Stream.empty();

  @override
  Future<TavernHistoryArchive> snapshot() async => current;

  @override
  Future<TavernHistoryMerge> preview(TavernHistoryArchive archive) async =>
      TavernHistoryMerge(added: archive.chats.length, duplicates: 0, conflicts: 0);

  @override
  Future<TavernHistoryMerge> restore(TavernHistoryArchive archive) async {
    restoreCalls++;
    current = archive;
    return preview(archive);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('cancel/skip is non-blocking, grant is prompted once, settings can grant later', () async {
    final d = _Documents();
    final t = _Source();
    final c = RelayHistoryCoordinator(documents: d, source: () => t);
    addTearDown(c.dispose);
    expect(await c.claimMissingNotice(), isFalse, reason: 'wait until the system actually checked the directory');
    await c.refresh();
    expect(await c.claimMissingNotice(), isTrue);
    expect(await c.claimMissingNotice(), isFalse);
    expect(await c.choose(), isFalse);
    expect(t.restoreCalls, 0);
    d.accepts = true;
    expect(await c.choose(), isTrue);
    expect(c.folder.value, RelayFolderStatus.ready);
  });

  test('after reinstall and grant, scans current folder and recovers newest valid archive', () async {
    final d = _Documents()
      ..accepts = true
      ..contents['z-invalid-file'] = Uint8List.fromList([0, 1, 2])
      ..unreadable.add('z-invalid-file')
      ..contents['newer'] = Uint8List.fromList([0, 1, 2])
      ..contents['earlier'] = fixture().encode();
    final fresh = _Source();
    final c = RelayHistoryCoordinator(documents: d, source: () => fresh);
    addTearDown(c.dispose);
    expect(await c.choose(), isTrue);
    expect(c.scan.value.restored, 1);
    expect(c.scan.value.unreadable, 2);
    expect(fresh.current.chats.single.title, 'local history');
    expect(await c.save(), isFalse, reason: 'recovered current snapshot is already on disk');
    expect(d.versionWrites, 0);
  });

  test(
    'restart retains grant, existing conversations are not silently replaced, lost grant only prompts once',
    () async {
      final d = _Documents()
        ..grant = RelayFolderStatus.ready
        ..contents['ok'] = fixture().encode();
      final local = _Source()..current = fixture();
      final c = RelayHistoryCoordinator(documents: d, source: () => local);
      addTearDown(c.dispose);
      await c.refresh();
      expect(c.scan.value.latest, isNotNull);
      expect(local.restoreCalls, 0);
      d.grant = RelayFolderStatus.lost;
      await c.refresh();
      expect(await c.claimMissingNotice(), isTrue);
      expect(await c.claimMissingNotice(), isFalse);
      expect(c.scan.value.latest, isNull, reason: 'do not offer archived bytes after permission is gone');
      expect(d.contents, contains('ok'));
    },
  );

  test('existing records require review and automated saves cannot hide the offered archive', () async {
    final saved = fixture(title: 'older copy');
    final d = _Documents()
      ..grant = RelayFolderStatus.ready
      ..contents['older'] = saved.encode();
    final local = _Source()..current = fixture();
    final c = RelayHistoryCoordinator(documents: d, source: () => local);
    addTearDown(c.dispose);
    await c.refresh();
    expect(c.scan.value.needsReview, isTrue);
    expect(c.scan.value.latest?.digest, saved.digest);
    expect(await c.save(background: true), isFalse);
    expect(d.versionWrites, 0);
    expect(local.restoreCalls, 0);
    expect(await c.save(), isTrue, reason: 'explicit manual backup keeps both physical versions');
    expect(d.contents, contains('older'));
    expect(d.versionWrites, 1);
    expect(c.scan.value.needsReview, isFalse);
  });

  test('manual picker cancellation and unauthenticated callbacks do not touch storage', () async {
    final d = _Documents();
    final local = _Source();
    var allowed = true;
    final c = RelayHistoryCoordinator(documents: d, source: () => local, allowed: () => allowed);
    addTearDown(c.dispose);
    expect(await c.pickArchive(), isNull);
    allowed = false;
    d.grant = RelayFolderStatus.ready;
    await c.refresh();
    expect(c.folder.value, RelayFolderStatus.checking);
    expect(local.restoreCalls, 0);
  });
}

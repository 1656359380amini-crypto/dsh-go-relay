import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum RelayFolderStatus { checking, ready, missing, lost }

abstract interface class RelayLocalDocuments {
  Future<RelayFolderStatus> status();
  Future<bool> chooseFolder();
  Future<List<String>> listArchives();
  Future<Uint8List> readArchive(String name);
  Future<bool> writeArchive(String name, Uint8List bytes);
  Future<Uint8List?> readSelectedArchive();
  Future<bool> saveRoleDocument(String name, Uint8List bytes);
}

final relayLocalDocumentsProvider = Provider<RelayLocalDocuments>((ref) => const AndroidRelayDocuments());

class AndroidRelayDocuments implements RelayLocalDocuments {
  const AndroidRelayDocuments();

  static const _channel = MethodChannel('dsh/relay-local-documents');

  @override
  Future<RelayFolderStatus> status() async => switch (await _channel.invokeMethod<String>('folderStatus')) {
    'ready' => RelayFolderStatus.ready,
    'lost' => RelayFolderStatus.lost,
    _ => RelayFolderStatus.missing,
  };

  @override
  Future<bool> chooseFolder() async => await _channel.invokeMethod<bool>('chooseFolder') ?? false;

  @override
  Future<List<String>> listArchives() async => await _channel.invokeListMethod<String>('listArchives') ?? const [];

  @override
  Future<Uint8List> readArchive(String name) async =>
      await _channel.invokeMethod<Uint8List>('readArchive', {'name': name}) ?? Uint8List(0);

  @override
  Future<bool> writeArchive(String name, Uint8List bytes) async =>
      await _channel.invokeMethod<bool>('writeArchive', {'name': name, 'bytes': bytes}) ?? false;

  @override
  Future<Uint8List?> readSelectedArchive() => _channel.invokeMethod<Uint8List>('readSelectedArchive');

  @override
  Future<bool> saveRoleDocument(String name, Uint8List bytes) async =>
      await _channel.invokeMethod<bool>('saveRoleDocument', {'name': name, 'bytes': bytes}) ?? false;
}

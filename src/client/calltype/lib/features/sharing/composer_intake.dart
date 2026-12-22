import 'dart:async';
import 'dart:convert';
import 'package:calltype_core/media/media_info.dart';
import 'package:calltype_core/storage/secret_store.dart';
import 'package:uuid/uuid.dart';
import '../chat/attachment_media.dart';
import '../media/media_store.dart';
import 'share_intake.dart';

/// One active composer gesture at a time. Paths are random private media
/// folders. Never persist an external path or a temporary browser blob URL.
class ComposerIntake implements ShareIntake {
  ComposerIntake(this.store, this.secrets, String identity)
    : _key = 'ct_composer_share:$identity';
  final MediaStore store;
  final SecretStore secrets;
  final String _key;
  final _changes = StreamController<void>.broadcast();
  @override
  Stream<void> get changes => _changes.stream;
  Completer<void>? _copying;
  String? target;
  Future<void> dispose() => _changes.close();
  Future<void> get idle => _copying?.future ?? Future.value();

  Future<void> stage(
    List<PickedMedia> files,
    String conversation,
    ShareSession session,
  ) async {
    session.check();
    if (_copying != null || files.isEmpty || files.length > maxShareItems) {
      throw const FormatException();
    }
    _copying = Completer<void>();
    final id = const Uuid().v4();
    var started = false;
    try {
      if ((await _readPending(cleanIncomplete: true)).isNotEmpty) {
        _changes.add(null);
        throw StateError('Review pending');
      }
      session.check();
      final items = <Map<String, Object>>[];
      var total = 0;
      for (final (i, file) in files.indexed) {
        final size = await file.length();
        session.check();
        total += size;
        if (total > maxShareBatchBytes || size < 1) {
          throw const FormatException();
        }
        items.add({
          'path': 'share-$id-$i',
          'name': normalizeMediaName(file.name),
          'size': size,
          'mime': file.mimeType?.isNotEmpty == true
              ? file.mimeType!
              : 'application/octet-stream',
        });
      }
      final manifest = <String, Object>{
        'v': 1,
        'id': id,
        'text': '',
        'items': items,
        'target': conversation,
        'createdAt': DateTime.now().toUtc().millisecondsSinceEpoch,
      };
      final payload = SharedPayload.parse(manifest);
      // Journal before copying so an interrupted copy is cleaned on reopen.
      await secrets.write(_key, jsonEncode({...manifest, 'incomplete': true}));
      started = true;
      for (final (i, item) in payload.items.indexed) {
        session.check();
        final result = await store.import(
          item.path,
          'data',
          files[i].openRead().map((chunk) {
            session.check();
            return chunk;
          }),
          maxBytes: item.size,
        );
        if (result.size != item.size) throw const FormatException();
      }
      session.check();
      await secrets.write(_key, jsonEncode(manifest));
      session.check();
      target = conversation;
      _changes.add(null);
    } catch (_) {
      if (started) await clear(id);
      rethrow;
    } finally {
      _copying!.complete();
      _copying = null;
    }
  }

  @override
  Future<List<SharedPayload>> pending() =>
      _readPending(cleanIncomplete: _copying == null);

  Future<List<SharedPayload>> _readPending({
    required bool cleanIncomplete,
  }) async {
    final value = await secrets.read(_key);
    if (value == null) return [];
    final map = jsonDecode(value) as Map<String, dynamic>;
    final payload = SharedPayload.parse(map);
    if (map['incomplete'] == true ||
        DateTime.now().difference(payload.createdAt) >=
            const Duration(hours: 24)) {
      if (cleanIncomplete) await clear(payload.id);
      return [];
    }
    target = map['target'] as String;
    return [payload];
  }

  @override
  Future<void> clear(String id) async {
    final value = await secrets.read(_key);
    if (value == null) return;
    final payload = SharedPayload.parse(jsonDecode(value));
    if (payload.id != id) return;
    for (var i = 0; i < payload.items.length; i++) {
      await store.deleteFolder('share-$id-$i');
    }
    await secrets.delete(_key);
    target = null;
  }

  Future<PickedMedia> open(SharedItem item) async => PickedMedia(
    name: item.name,
    mimeType: item.mime,
    length: () async => item.size,
    read: () async => (await store.readBytes(item.path, 'data'))!,
    openRead: () async* {
      var size = 0;
      await for (final chunk in await store.openRead(item.path, 'data')) {
        size += chunk.length;
        if (size > item.size) throw const FormatException();
        yield chunk;
      }
      if (size != item.size) throw const FormatException();
    },
  );
}

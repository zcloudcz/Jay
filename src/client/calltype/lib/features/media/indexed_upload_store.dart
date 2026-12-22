import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:idb_shim/idb.dart';
import 'package:uuid/uuid.dart';
import 'media_store.dart';
import 'media_store_memory.dart';

/// Persist staged files and outgoing uploads, one file per media folder.
/// Received downloads retain Jay's session-only browser policy. A rename moves
/// just the pointer, never a video-sized value, in one IndexedDB transaction.
class IndexedUploadStore extends MemoryMediaStore {
  IndexedUploadStore(this.factory);
  final IdbFactory factory;
  static const _table = 'uploads';
  late final _db = factory.open(
    'jay-media-v1',
    version: 1,
    onUpgradeNeeded: (event) => event.database.createObjectStore(_table),
  );

  Future<T> _transaction<T>(
    Future<T> Function(ObjectStore) run, {
    bool write = false,
  }) async {
    final tx = (await _db).transaction(
      _table,
      write ? idbModeReadWrite : idbModeReadOnly,
    );
    final result = await run(tx.objectStore(_table));
    await tx.completed;
    return result;
  }

  Future<Map?> _meta(String folder) async =>
      await _transaction((s) => s.getObject('f:$folder')) as Map?;

  Future<void> _remove(ObjectStore s, Map meta) async {
    final id = meta['id'];
    await s.delete(KeyRange.bound('c:$id:', 'c:$id;'));
  }

  @override
  Future<StoredMedia> import(
    String folder,
    String name,
    Stream<List<int>> source, {
    required int maxBytes,
  }) async {
    final id = const Uuid().v4();
    final digest = _DigestSink();
    final hash = sha256.startChunkedConversion(digest);
    var size = 0;
    var n = 0;
    final buffer = BytesBuilder(copy: false);
    Future<void> flush() async {
      final bytes = buffer.takeBytes();
      await _transaction((s) => s.put(bytes, 'c:$id:${n++}'), write: true);
    }

    // A tab may close between chunks. Keep a journal entry so draft
    // cleanup can also remove the chunks of an incomplete import.
    await _transaction((s) async {
      final old = await s.getObject('p:$folder');
      if (old is Map) await _remove(s, old);
      await s.put({'id': id}, 'p:$folder');
    }, write: true);
    try {
      await for (final data in source) {
        size += data.length;
        if (size > maxBytes) throw MediaTooLarge(maxBytes);
        hash.add(data);
        for (var start = 0; start < data.length;) {
          final end = (start + _chunk - buffer.length).clamp(0, data.length);
          buffer.add(data.sublist(start, end));
          if (buffer.length == _chunk) await flush();
          start = end;
        }
      }
      if (buffer.isNotEmpty) await flush();
      hash.close();
      await _transaction((s) async {
        final old = await s.getObject('f:$folder');
        if (old is Map) await _remove(s, old);
        await s.put({'name': name, 'size': size, 'id': id}, 'f:$folder');
        await s.delete('p:$folder');
      }, write: true);
      return StoredMedia(
        size: size,
        sha256: Uint8List.fromList(digest.value!.bytes),
      );
    } catch (_) {
      await _transaction((s) async {
        await _remove(s, {'id': id});
        await s.delete('p:$folder');
      }, write: true);
      rethrow;
    }
  }

  @override
  Future<bool> exists(String folder, String name) async =>
      (await _meta(folder))?['name'] == name ||
      await super.exists(folder, name);

  @override
  Future<MediaReader> openReader(String folder, String name) async {
    final meta = await _meta(folder);
    if (meta == null || meta['name'] != name) {
      return super.openReader(folder, name);
    }
    return _Reader(this, meta['id'] as String, meta['size'] as int);
  }

  @override
  Future<Stream<List<int>>> openRead(String folder, String name) async {
    final reader = await openReader(folder, name);
    if (reader is! _Reader) return super.openRead(folder, name);
    return reader.stream();
  }

  @override
  Future<Uint8List?> readBytes(String folder, String name) async {
    final meta = await _meta(folder);
    if (meta == null || meta['name'] != name) {
      return super.readBytes(folder, name);
    }
    return (await openReader(folder, name)).read(0, meta['size'] as int);
  }

  @override
  Future<void> renameFolder(String from, String to) async {
    if (from == to) return;
    await _transaction((s) async {
      final meta = await s.getObject('f:$from');
      if (meta == null) return;
      final old = await s.getObject('f:$to');
      if (old is Map) await _remove(s, old);
      await s.put(meta, 'f:$to');
      await s.delete('f:$from');
    }, write: true);
    await super.renameFolder(from, to);
  }

  @override
  Future<void> deleteFolder(String folder) async {
    await _transaction((s) async {
      final old = await s.getObject('f:$folder');
      if (old is Map) await _remove(s, old);
      await s.delete('f:$folder');
      final partial = await s.getObject('p:$folder');
      if (partial is Map) await _remove(s, partial);
      await s.delete('p:$folder');
    }, write: true);
    await super.deleteFolder(folder);
  }

  @override
  Future<void> deleteAll() async {
    await _transaction((s) => s.clear(), write: true);
    await super.deleteAll();
  }
}

const _chunk = 1024 * 1024;

class _Reader implements MediaReader {
  _Reader(this.store, this.id, this.size);
  final IndexedUploadStore store;
  final String id;
  final int size;
  @override
  Future<Uint8List> read(int offset, int length) async {
    RangeError.checkValidRange(offset, offset + length, size);
    final bytes = BytesBuilder(copy: false);
    while (bytes.length < length) {
      final chunk =
          await store._transaction(
                (s) => s.getObject('c:$id:${offset ~/ _chunk}'),
              )
              as Uint8List;
      final start = offset % _chunk;
      final end = (start + length - bytes.length).clamp(0, chunk.length);
      if (end <= start) throw StateError('Incomplete media');
      bytes.add(Uint8List.sublistView(chunk, start, end));
      offset += end - start;
    }
    return bytes.takeBytes();
  }

  Stream<List<int>> stream() async* {
    for (var i = 0; i < size; i += _chunk) {
      yield await read(i, (size - i).clamp(0, _chunk));
    }
  }

  @override
  Future<void> close() async {}
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

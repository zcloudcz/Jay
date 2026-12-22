import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'media_store.dart';

/// Session-only downloads on web and an in-memory test double. The web cap (512 MiB) bounds what one file can cost.
class MemoryMediaStore implements MediaStore {
  MemoryMediaStore({this.autoBudgetBytes = 200 * 1024 * 1024});

  final int autoBudgetBytes;
  // Insertion order is LRU order; reservations include partial/in-flight
  // downloads so concurrent workers cannot each spend the same free bytes.
  final _automatic = <String, int>{};
  final _reserved = <String>{};
  // Reconnects and chat-open scans must not cycle an evicted working set.
  // Explicit taps/gallery intent still use the ordinary budget admission.
  final _autoEvicted = <String>{};
  bool wasAutoEvicted(String folder) => _autoEvicted.contains(folder);
  final _displayed = <String, int>{};
  void Function(String folder)? onAutoEvicted;

  int get automaticBytes => _automatic.values.fold(0, (a, b) => a + b);

  bool canAutoDownload(String folder, int size) {
    if (_automatic.containsKey(folder)) return true;
    final reclaimable = _automatic.entries.where((e) =>
      !_reserved.contains(e.key) && !_displayed.containsKey(e.key))
      .fold<int>(0, (sum, e) => sum + e.value);
    return size >= 0 && size <= autoBudgetBytes &&
        automaticBytes - reclaimable + size <= autoBudgetBytes;
  }

  bool reserveAuto(String folder, int size) {
    if (_automatic.containsKey(folder)) {
      _reserved.add(folder);
      return true;
    }
    if (!canAutoDownload(folder, size)) return false;
    for (final id in _automatic.keys.toList()) {
      if (automaticBytes + size <= autoBudgetBytes) break;
      if (_reserved.contains(id) || _displayed.containsKey(id)) continue;
      _automatic.remove(id);
      _autoEvicted.add(id);
      _files.removeWhere((key, _) => key.startsWith('$id/'));
      _parts.removeWhere((key, _) => key.startsWith('$id/'));
      onAutoEvicted?.call(id);
    }
    _automatic[folder] = size;
    _reserved.add(folder);
    return true;
  }

  /// Explicit intent owns both partial and completed bytes outside auto LRU.
  void promoteToManual(String folder) {
    _automatic.remove(folder);
    _reserved.remove(folder);
    _autoEvicted.remove(folder);
  }

  void finishAuto(String folder, {required bool success}) {
    _reserved.remove(folder);
    if (!success && !_parts.keys.any((key) => key.startsWith('$folder/'))) {
      _automatic.remove(folder);
    }
    // Failed/cancelled partial files keep their conservative reservation
    // until resumed or evicted, so .part never escapes the memory budget.
  }

  /// Reference counted because a bubble and the gallery can display the same
  /// file. Call with false on disposal and when a page leaves the 3-page LRU.
  void setDisplayed(String folder, bool displayed) {
    if (displayed) {
      _displayed[folder] = (_displayed[folder] ?? 0) + 1;
      _touch(folder);
    } else {
      final count = _displayed[folder] ?? 0;
      if (count <= 1) { _displayed.remove(folder); }
      else { _displayed[folder] = count - 1; }
    }
  }

  void _touch(String folder) {
    final bytes = _automatic.remove(folder);
    if (bytes != null) _automatic[folder] = bytes;
  }

  final _files = <String, Uint8List>{};
  final _parts = <String, BytesBuilder>{};

  String _key(String folder, String name) => '$folder/$name';

  @override
  bool get persistent => false;

  @override
  Future<String?> pathOf(String folder, String name) async => null;

  @override
  Future<bool> exists(String folder, String name) async =>
      _files.containsKey(_key(folder, name));

  /// Direct access for web playback and tests.
  Uint8List? bytesOf(String folder, String name) {
    _touch(folder);
    return _files[_key(folder, name)];
  }

  void put(String folder, String name, Uint8List bytes) =>
      _files[_key(folder, name)] = bytes;

  @override
  Future<StoredMedia> import(
    String folder,
    String name,
    Stream<List<int>> source, {
    required int maxBytes,
  }) async {
    final builder = BytesBuilder(copy: false);
    final digest = _DigestSink();
    final hash = crypto.sha256.startChunkedConversion(digest);
    await for (final data in source) {
      if (builder.length + data.length > maxBytes) {
        throw MediaTooLarge(maxBytes);
      }
      builder.add(data);
      hash.add(data);
    }
    hash.close();
    final bytes = builder.takeBytes();
    _files[_key(folder, name)] = bytes;
    return StoredMedia(
      size: bytes.length,
      sha256: Uint8List.fromList(digest.value!.bytes),
    );
  }

  @override
  Future<MediaReader> openReader(String folder, String name) async {
    final bytes = _files[_key(folder, name)];
    if (bytes == null) throw StateError('missing $folder/$name');
    return _MemoryReader(bytes);
  }

  @override
  Future<Stream<List<int>>> openRead(String folder, String name) async {
    final bytes = _files[_key(folder, name)];
    if (bytes == null) throw StateError('missing $folder/$name');
    return Stream.value(bytes);
  }

  @override
  Future<Uint8List?> readBytes(String folder, String name) async =>
      bytesOf(folder, name);

  @override
  Future<MediaPartWriter> openPart(String folder, String name) async =>
      _MemoryPart(this, _key(folder, name));

  @override
  Future<void> renameFolder(String from, String to) async {
    for (final key in _files.keys.toList()) {
      if (key.startsWith('$from/')) {
        _files['$to/${key.substring(from.length + 1)}'] = _files.remove(key)!;
      }
    }
  }

  @override
  Future<void> deleteAll() async {
    _files.clear();
    _parts.clear();
    _automatic.clear();
    _autoEvicted.clear();
    _reserved.clear();
    _displayed.clear();
  }

  @override
  Future<void> deleteFolder(String folder) async {
    _automatic.remove(folder);
    _reserved.remove(folder);
    _displayed.remove(folder);
    _files.removeWhere((key, _) => key.startsWith('$folder/'));
    _parts.removeWhere((key, _) => key.startsWith('$folder/'));
  }
}

class _MemoryReader implements MediaReader {
  _MemoryReader(this._bytes);
  final Uint8List _bytes;
  @override
  Future<Uint8List> read(int offset, int length) async =>
      Uint8List.sublistView(_bytes, offset, offset + length);
  @override
  Future<void> close() async {}
}

class _MemoryPart implements MediaPartWriter {
  _MemoryPart(this._store, this._key)
    : _builder = _store._parts[_key] ??= BytesBuilder(copy: false);
  final MemoryMediaStore _store;
  final String _key;
  BytesBuilder _builder;

  @override
  int get existingLength => _builder.length;

  @override
  Stream<List<int>> readExisting() => Stream.value(_builder.toBytes());

  @override
  Future<void> truncate(int length) async {
    final bytes = _builder.toBytes();
    _builder = _store._parts[_key] = BytesBuilder(copy: false)
      ..add(Uint8List.sublistView(bytes, 0, length));
  }

  @override
  Future<void> append(Uint8List bytes) async => _builder.add(bytes);

  @override
  Future<void> commit() async {
    _store._files[_key] = _builder.takeBytes();
    _store._parts.remove(_key);
  }

  @override
  Future<void> discard() async => _store._parts.remove(_key);

  @override
  Future<void> close() async {}
}

/// Collects the single digest of a chunked SHA-256 conversion.
class _DigestSink implements Sink<crypto.Digest> {
  crypto.Digest? value;
  @override
  void add(crypto.Digest data) => value = data;
  @override
  void close() {}
}

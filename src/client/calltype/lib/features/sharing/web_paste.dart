import 'dart:js_interop';
import 'package:desktop_drop/desktop_drop.dart' show DropItemDirectory;
import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;
import 'package:image_picker/image_picker.dart' show XFile;
import '../chat/attachment_media.dart';

VoidCallback listenPaste(
  bool Function() active,
  ValueChanged<List<PickedMedia>> submit,
) {
  final listener = ((web.ClipboardEvent event) {
    final files = event.clipboardData?.files;
    if (files == null || files.length == 0 || !active()) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    submit([for (var i = 0; i < files.length; i++) _clipboard(files.item(i)!)]);
  }).toJS;
  web.window.addEventListener('paste', listener, true.toJS);
  return () => web.window.removeEventListener('paste', listener, true.toJS);
}

PickedMedia _clipboard(web.File file) =>
    _fromBlob(file.name, file.type, () async => file);

void releaseDropUrls(Iterable<XFile> files) {
  for (final file in files) {
    if (file is DropItemDirectory) releaseDropUrls(file.children);
    web.URL.revokeObjectURL(file.path);
  }
}

Future<web.Blob> loadDropBlob(String url) async {
  if (!url.startsWith('blob:')) throw const FormatException();
  final response = await web.window.fetch(url.toJS).toDart;
  if (!response.ok) throw const FormatException();
  return response.blob().toDart;
}

PickedMedia pickedFile(
  XFile file, {
  Future<web.Blob> Function(String) load = loadDropBlob,
}) => _fromBlob(file.name, file.mimeType, () => load(file.path));

PickedMedia _fromBlob(
  String name,
  String? type,
  Future<web.Blob> Function() load,
) {
  // URL-backed XFile.openRead re-fetches the entire source for every range.
  // Resolve lazily so batch validation can stop before opening later files.
  late final source = load();
  return PickedMedia(
    name: name,
    mimeType: type,
    length: () async => (await source).size,
    read: () async =>
        (await (await source).arrayBuffer().toDart).toDart.asUint8List(),
    openRead: () async* {
      final blob = await source;
      const chunk = 1024 * 1024;
      for (var start = 0; start < blob.size; start += chunk) {
        yield (await blob.slice(start, start + chunk).arrayBuffer().toDart)
            .toDart
            .asUint8List();
      }
    },
  );
}

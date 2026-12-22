import 'dart:js_interop';
import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;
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
    submit([for (var i = 0; i < files.length; i++) _picked(files.item(i)!)]);
  }).toJS;
  web.window.addEventListener('paste', listener, true.toJS);
  return () => web.window.removeEventListener('paste', listener, true.toJS);
}

PickedMedia _picked(web.File file) => PickedMedia(
  name: file.name,
  mimeType: file.type,
  length: () async => file.size,
  read: () async => (await file.arrayBuffer().toDart).toDart.asUint8List(),
  openRead: () async* {
    const chunk = 1024 * 1024;
    for (var start = 0; start < file.size; start += chunk) {
      yield (await file.slice(start, start + chunk).arrayBuffer().toDart).toDart
          .asUint8List();
    }
  },
);

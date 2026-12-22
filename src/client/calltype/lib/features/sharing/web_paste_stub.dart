import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart' show XFile;
import '../chat/attachment_media.dart';

void releaseDropUrls(Iterable<XFile> files) {}

PickedMedia pickedFile(XFile file) => PickedMedia(
  name: file.name,
  length: file.length,
  read: file.readAsBytes,
  mimeType: file.mimeType,
  openRead: file.openRead,
);

VoidCallback listenPaste(
  bool Function() active,
  ValueChanged<List<PickedMedia>> submit,
) => () {};

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:image_picker/image_picker.dart' show XFile;
import 'package:pasteboard/pasteboard.dart';
import 'package:provider/provider.dart';
import '../chat/attachment_media.dart';
import 'share_intake.dart';
import 'web_paste_stub.dart' if (dart.library.js_interop) 'web_paste.dart';

abstract interface class ComposerShares {
  ShareGate? get gate;
  Future<void> stage(
    List<PickedMedia> files,
    String conversation,
    ShareSession lease,
  );
  void failed();
}

PickedMedia pickedFile(XFile file) => PickedMedia(
  name: file.name,
  length: file.length,
  read: file.readAsBytes,
  mimeType: file.mimeType,
  openRead: !kIsWeb
      ? file.openRead
      : () async* {
          // XFile's web openRead without offsets materializes the entire blob.
          final length = await file.length();
          const chunk = 1024 * 1024;
          for (var start = 0; start < length; start += chunk) {
            yield* file.openRead(start, (start + chunk).clamp(0, length));
          }
        },
);

/// Override Flutter's paste action only for a focused desktop composer.
/// Forward ordinary text to EditableText's own platform paste action.
class BinaryPaste extends StatefulWidget {
  const BinaryPaste({
    super.key,
    required this.focus,
    required this.conversation,
    required this.child,
  });
  final FocusNode focus;
  final String conversation;
  final Widget child;
  @override
  State<BinaryPaste> createState() => _BinaryPasteState();
}

class _BinaryPasteState extends State<BinaryPaste> {
  VoidCallback? _detach;
  ComposerShares? _shares;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _shares = context.read<ComposerShares?>();
    if (kIsWeb && _shares != null) {
      _detach ??= listenPaste(() => _active && widget.focus.hasFocus, _submit);
    }
  }

  bool get _active =>
      mounted &&
      ModalRoute.isCurrentOf(context) != false &&
      _shares?.gate?.canPresent == true;
  @override
  void dispose() {
    _detach?.call();
    super.dispose();
  }

  void _submit(List<PickedMedia> files) {
    if (!_active) return;
    final shares = _shares!;
    shares.stage(files, widget.conversation, shares.gate!.capture());
  }

  Future<void> _drop(DropDoneDetails event) async {
    if (!_active || event.files.isEmpty) return;
    final shares = _shares!;
    final lease = shares.gate!.capture();
    final bookmarks = <Uint8List>[];
    try {
      if (event.files.length > maxShareItems ||
          event.files.any((file) => file is DropItemDirectory)) {
        throw const FormatException();
      }
      for (final file in event.files) {
        final bookmark = file.extraAppleBookmark;
        if (bookmark != null &&
            await DesktopDrop.instance.startAccessingSecurityScopedResource(
              bookmark: bookmark,
            )) {
          bookmarks.add(bookmark);
        }
        lease.check();
      }
      if (_active) {
        await shares.stage(
          event.files.map(pickedFile).toList(),
          widget.conversation,
          lease,
        );
      }
    } catch (_) {
      if (_active) shares.failed();
    } finally {
      for (final bookmark in bookmarks) {
        await DesktopDrop.instance.stopAccessingSecurityScopedResource(
          bookmark: bookmark,
        );
      }
    }
  }

  Future<void> _paste(VoidCallback text) async {
    if (!widget.focus.hasFocus) return;
    if (!_active) {
      // App lock already removes focus. A call or an initializing binary
      // adapter should not disable ordinary paste in a visible editor.
      if (_shares?.gate == null || _shares?.gate?.callActive == true) text();
      return;
    }
    final shares = _shares!;
    final lease = shares.gate!.capture();
    try {
      final paths = await Pasteboard.files();
      lease.check();
      if (!_active || !widget.focus.hasFocus) return;
      if (paths.isNotEmpty) {
        _submit([for (final path in paths) pickedFile(XFile(path))]);
        return;
      }
      final bytes = await Pasteboard.image;
      lease.check();
      if (!_active || !widget.focus.hasFocus) return;
      if (bytes == null || bytes.isEmpty) {
        text();
      } else {
        _submit([
          PickedMedia.bytes('clipboard.png', bytes, mimeType: 'image/png'),
        ]);
      }
    } catch (_) {
      if (_active && widget.focus.hasFocus) text();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_shares == null || AttachmentMedia.isMobile) return widget.child;
    return DropTarget(
      onDragDone: _drop,
      child: kIsWeb
          ? widget.child
          : Actions(
              actions: {PasteTextIntent: _PasteAction(_paste)},
              child: widget.child,
            ),
    );
  }
}

class _PasteAction extends Action<PasteTextIntent> {
  _PasteAction(this.paste);
  final Future<void> Function(VoidCallback) paste;
  @override
  Object? invoke(PasteTextIntent intent) {
    final fallback = callingAction;
    paste(() => fallback?.invoke(intent));
    return null;
  }
}

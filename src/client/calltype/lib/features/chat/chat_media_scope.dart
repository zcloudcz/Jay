import 'dart:async';

import 'package:calltype_core/storage/database.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../media/media_auto_runtime.dart';
import '../media/media_gallery.dart';
import 'chat_controller.dart';

/// The timeline and a thread can both be mounted. Each owns its own source.
class ChatMediaScope extends StatefulWidget {
  const ChatMediaScope({
    super.key,
    required this.controller,
    required this.child,
  });
  final ChatController controller;
  final Widget child;
  @override
  State<ChatMediaScope> createState() => _ChatMediaScopeState();
}

class _ChatMediaScopeState extends State<ChatMediaScope> {
  final _source = MediaGallerySource();
  List<Message> _previous = const [];
  late final MediaAutoDownloadRuntime? _runtime;
  @override
  void initState() {
    super.initState();
    _runtime = context.read<MediaAutoDownloadRuntime?>();
    widget.controller.addListener(_snapshot);
    _snapshot();
  }

  void _snapshot() {
    final rows = widget.controller.messages
        .where((m) => m.type == 'file' || m.type == 'media')
        .toList();
    if (listEquals(rows, _previous)) return;
    _previous = rows;
    _source.updateMessages(rows);
    unawaited(_runtime?.scanMessages(rows).catchError((Object _) {}));
  }

  @override
  void dispose() {
    widget.controller.removeListener(_snapshot);
    _source.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      ChangeNotifierProvider<MediaGallerySource>.value(
        value: _source,
        child: widget.child,
      );
}

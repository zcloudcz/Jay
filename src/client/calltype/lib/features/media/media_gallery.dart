import 'package:calltype_core/media/media_info.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter/foundation.dart';

import '../chat/attachment.dart';
import '../chat/image_compression.dart' show isImageAttachmentName;

/// Visual attachments in a single ChatController scope (already filtered to
/// one conversation's main timeline OR one thread). Relay items stay in the
/// sequence even when not local or expired, so indices match the conversation.
sealed class MediaGalleryItem {
  const MediaGalleryItem({
    required this.messageId,
    required this.senderId,
    required this.createdAt,
  });
  final String messageId;
  final String senderId;
  final DateTime createdAt;
  String get name;
}

class InlineImageItem extends MediaGalleryItem {
  const InlineImageItem({
    required super.messageId,
    required super.senderId,
    required super.createdAt,
    required this.attachment,
  });
  final Attachment attachment;
  @override
  String get name => attachment.name;
}

class RelayMediaItem extends MediaGalleryItem {
  const RelayMediaItem({
    required super.messageId,
    required super.senderId,
    required super.createdAt,
    required this.info,
  });
  final MediaInfo info;
  @override
  String get name => info.name;
}

List<MediaGalleryItem> buildGalleryItems(Iterable<Message> messages) {
  final input = messages.toList();
  final positions = {for (var i = 0; i < input.length; i++) input[i].id: i};
  final rows = input.where((m) => !m.deleted).toList()
    ..sort((a, b) {
      final time = a.createdAt.compareTo(b.createdAt);
      // ChatController supplies newest-first rows including a SQLite-rowid
      // tie break. Reverse that input order for equal stored seconds: Message
      // itself does not expose rowid, and sorting random UUIDs would shuffle
      // a burst of photos relative to their bubbles.
      return time != 0 ? time : positions[b.id]!.compareTo(positions[a.id]!);
    });
  final items = <MediaGalleryItem>[];
  final seen = <String>{};
  for (final m in rows) {
    if (!seen.add(m.id)) continue;
    if (m.type == 'media') {
      final info = MediaInfo.tryDecode(m.body);
      if (info == null ||
          (info.kind != MediaKind.image && info.kind != MediaKind.video)) {
        continue;
      }
      items.add(
        RelayMediaItem(
          messageId: m.id,
          senderId: m.senderId,
          createdAt: m.createdAt,
          info: info,
        ),
      );
    } else if (m.type == 'file' && m.body != null) {
      try {
        final attachment = Attachment.decode(m.body!);
        if (isImageAttachmentName(attachment.name)) {
          items.add(
            InlineImageItem(
              messageId: m.id,
              senderId: m.senderId,
              createdAt: m.createdAt,
              attachment: attachment,
            ),
          );
        }
      } catch (_) {
        // A corrupt restored file is not a gallery page; the chat's fallback
        // remains responsible for rendering it without crashing the timeline.
      }
    }
  }
  return List.unmodifiable(items);
}

/// Non-widget source. ChatScreen owns it, listens to its ChatController and
/// calls updateMessages(controller.messages). Expose through Provider.value;
/// do not query the entire conversation again (that would mix thread scopes).
class MediaGallerySource extends ChangeNotifier {
  MediaGallerySource([Iterable<Message> messages = const []])
    : _items = buildGalleryItems(messages);
  MediaGallerySource.fromItems(Iterable<MediaGalleryItem> items)
    : _items = List.unmodifiable(items);

  List<MediaGalleryItem> _items;
  List<MediaGalleryItem> get items => _items;

  void updateMessages(Iterable<Message> messages) {
    _items = buildGalleryItems(messages);
    notifyListeners();
  }
}

/// One open gallery's keyed selection. New messages APPEND to this session,
/// even if their timestamp is backdated. Existing pages are refreshed and
/// deleted pages disappear; current message id never changes just on append.
/// UI owns PageController and maps this index to a jump only when necessary.
class MediaGallerySession extends ChangeNotifier {
  MediaGallerySession({required this.source, required String initialMessageId})
    : _items = List.of(source.items) {
    final index = _items.indexWhere((i) => i.messageId == initialMessageId);
    _index = index < 0 ? 0 : index;
    source.addListener(_refresh);
  }
  final MediaGallerySource source;
  List<MediaGalleryItem> _items;
  late int _index;
  List<MediaGalleryItem> get items => List.unmodifiable(_items);
  int get index => _index;
  MediaGalleryItem? get current => _items.isEmpty ? null : _items[_index];

  void select(int index) {
    if (index < 0 || index >= _items.length || index == _index) return;
    _index = index;
    notifyListeners();
  }

  void previous() => select(_index - 1);
  void next() => select(_index + 1);
  void first() => select(0);
  void last() => select(_items.length - 1);

  void _refresh() {
    final selected = current?.messageId;
    final fresh = {for (final item in source.items) item.messageId: item};
    _items = [
      for (final old in _items) ?fresh.remove(old.messageId),
      ...fresh.values,
    ];
    final kept = _items.indexWhere((i) => i.messageId == selected);
    _index = kept >= 0
        ? kept
        : (_items.isEmpty ? 0 : _index.clamp(0, _items.length - 1));
    notifyListeners();
  }

  @override
  void dispose() {
    source.removeListener(_refresh);
    super.dispose();
  }
}

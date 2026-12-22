import 'package:flutter/widgets.dart';

/// Flutter budgets decoded pixels, but a MemoryImage key also retains the
/// original file. Share ownership across previews, bubbles and gallery pages.
class MediaImageCache {
  static final _users = <ImageProvider, int>{};

  static void retain(ImageProvider image) {
    _users[image] = (_users[image] ?? 0) + 1;
  }

  static Future<void> release(ImageProvider image) async {
    final remaining = _users[image]! - 1;
    if (remaining > 0) {
      _users[image] = remaining;
      return;
    }
    _users.remove(image);
    // A replacement widget can acquire the same provider during this frame.
    final key = await image.obtainKey(ImageConfiguration.empty);
    if (!_users.containsKey(image)) imageCache.evict(key);
  }
}

/// Track the exact provider created by Image.memory, including resize and DPR.
class ScopedMediaImage extends StatefulWidget {
  const ScopedMediaImage(this.image, {super.key});
  final Image image;

  @override
  State<ScopedMediaImage> createState() => _ScopedMediaImageState();
}

class _ScopedMediaImageState extends State<ScopedMediaImage> {
  @override
  void initState() {
    super.initState();
    MediaImageCache.retain(widget.image.image);
  }

  @override
  void didUpdateWidget(ScopedMediaImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image.image != widget.image.image) {
      MediaImageCache.retain(widget.image.image);
      MediaImageCache.release(oldWidget.image.image);
    }
  }

  @override
  void dispose() {
    MediaImageCache.release(widget.image.image);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.image;
}

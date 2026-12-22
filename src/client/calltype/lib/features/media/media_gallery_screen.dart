import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../../l10n/l10n.dart';
import '../chat/image_attachment.dart';
import 'media_auto_download.dart';
import 'media_bubble.dart';
import 'media_device.dart';
import 'media_device_io.dart'
    if (dart.library.js_interop) 'media_device_web.dart'
    as platform;
import 'media_gallery.dart';
import 'media_image_cache.dart';
import 'media_message.dart';
import 'media_service.dart';

/// Capture chat dependencies before pushing a route above the chat providers.
class GalleryContext {
  const GalleryContext(this.media, this.sender, {this.source});
  final MediaService media;
  final String Function(String) sender;
  final MediaGallerySource? source;

  static GalleryContext lookup(
    BuildContext context,
    String? id, {
    MediaService? media,
  }) {
    final chat = context.read<GalleryContext?>();
    final source = context.read<MediaGallerySource?>();
    return GalleryContext(
      media ?? chat?.media ?? MediaService.instance,
      chat?.sender ?? (id) => id,
      source: source != null && source.items.any((i) => i.messageId == id)
          ? source
          : null,
    );
  }
}

RelayMediaItem _relay(String id, MediaInfo info) => RelayMediaItem(
  messageId: id,
  senderId: '',
  createdAt: DateTime.now(),
  info: info,
);

Widget singleRelayGallery(
  MediaInfo info,
  MediaService media, {
  Uint8List? bytes,
}) => MediaGalleryScreen(
  initial: _relay(info.id, info),
  gallery: GalleryContext(media, (id) => id),
  bytes: bytes,
);

Future<void> openRelayGallery(
  BuildContext context,
  String id,
  MediaInfo info,
  MediaService media,
) {
  final gallery = GalleryContext.lookup(context, id, media: media);
  return Navigator.of(context).push(
    MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) =>
          MediaGalleryScreen(initial: _relay(id, info), gallery: gallery),
    ),
  );
}

typedef GalleryVideoFactory =
    VideoPlayerController Function({
      String? path,
      Uint8List? bytes,
      required String mime,
    });

class MediaGalleryScreen extends StatefulWidget {
  const MediaGalleryScreen({
    super.key,
    required this.initial,
    this.gallery,
    this.bytes,
    this.videoFactory = platform.videoControllerFor,
  });
  final MediaGalleryItem initial;
  final GalleryContext? gallery;
  final Uint8List? bytes;
  final GalleryVideoFactory videoFactory;
  @override
  State<MediaGalleryScreen> createState() => _GalleryState();
}

class _CachedPage {
  _CachedPage(this.item, this.info);
  final MediaGalleryItem item;
  final MediaInfo? info;
  ResizeImage? image;
  String? caption;
  bool failed = false;
}

class _GalleryState extends State<MediaGalleryScreen> {
  late final _media = widget.gallery?.media ?? MediaService.instance;
  late final _owned = widget.gallery?.source == null
      ? MediaGallerySource.fromItems([widget.initial])
      : null;
  late final _session = MediaGallerySession(
    source: _owned ?? widget.gallery!.source!,
    initialMessageId: widget.initial.messageId,
  );
  late final _pages = PageController(initialPage: _session.index);
  late List<MediaGalleryItem> _items;
  String? _selected;
  int _index = 0;
  int _width = 0;
  final _cache = <String, _CachedPage>{};
  Timer? _timer;
  VoidCallback? _withdraw;
  late final MediaAutoDownloader? _queue;
  bool _zoom = false;
  bool _swiping = false;
  bool _closing = false;
  bool _dwellElapsed = false;
  bool _attempted = false;
  bool _autoplay = true;

  @override
  void initState() {
    super.initState();
    _queue = context.read<MediaAutoDownloader?>();
    _items = _session.items;
    _selected = _session.current?.messageId;
    _index = _session.index;
    _session.addListener(_changed);
    _media.addListener(_progress);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final width =
        (MediaQuery.sizeOf(context).width *
                MediaQuery.devicePixelRatioOf(context))
            .round();
    if (width != _width) {
      _width = width;
      _trim({});
      _sync();
    }
  }

  void _changed() {
    final oldIndex = _index;
    final previous = _items.isEmpty ? null : _items[_index];
    _items = _session.items;
    _index = _session.index;
    if (previous != _session.current) {
      _withdraw?.call();
      _withdraw = null;
      _selected = _session.current?.messageId;
      _zoom = false;
      _dwellElapsed = false;
      _attempted = false;
      _autoplay = false;
      _timer?.cancel();
      _timer = null;
      _releasePlayer();
    }
    if (!_swiping &&
        oldIndex != _index &&
        _pages.hasClients &&
        _items.isNotEmpty) {
      _pages.jumpToPage(_index);
    }
    _progress();
  }

  void _progress() {
    if (_closing) return;
    _sync();
    setState(() {});
  }

  bool _local(MediaInfo info) =>
      widget.bytes != null || _media.isLocal(info) == true;

  void _trim(Set<String> keep) {
    for (final id in _cache.keys.where((id) => !keep.contains(id)).toList()) {
      final page = _cache.remove(id)!;
      if (page.info case final info?) _media.setDisplayed(info, false);
      if (page.image case final image?) {
        unawaited(MediaImageCache.release(image));
      }
    }
  }

  // Only local neighbours are warmed. The active page alone owns a dwell
  // timer, and only its original video tap can trigger playback.
  void _sync() {
    final window = _items
        .skip(_index > 0 ? _index - 1 : 0)
        .take(_index > 0 ? 3 : 2)
        .where(
          (item) =>
              item is InlineImageItem || _local((item as RelayMediaItem).info),
        )
        .toList();
    _trim({
      for (final item in window)
        if (_cache[item.messageId]?.item == item) item.messageId,
    });
    for (final item in window) {
      if (_cache.containsKey(item.messageId)) continue;
      final info = item is RelayMediaItem ? item.info : null;
      final page = _cache[item.messageId] = _CachedPage(item, info);
      if (info != null) _media.setDisplayed(info, true);
      if (info?.kind != MediaKind.video) unawaited(_load(item, page));
    }
    final current = _session.current;
    if (current is! RelayMediaItem) return;
    final info = current.info;
    if (_local(info)) {
      if (_autoplay &&
          info.kind == MediaKind.video &&
          MediaDevice.instance.inAppVideo) {
        _autoplay = false;
        unawaited(_toggle());
      }
      return;
    }
    if (_media.isLocal(info) == false) _autoplay = false;
    if (info.kind != MediaKind.image || _attempted) return;
    if (!_dwellElapsed) {
      _timer ??= Timer(const Duration(milliseconds: 300), () {
        if (_closing || !mounted || _selected != current.messageId) return;
        _dwellElapsed = true;
        _sync();
      });
      return;
    }
    // A slow existence lookup will notify us again. Consume the intent
    // before download can synchronously publish progress or a cancellation.
    if (_media.isLocal(info) != false) return;
    _attempted = true;
    if (!_closing &&
        ModalRoute.of(context)?.isCurrent == true &&
        _allowed(info) &&
        _media.downloadOf(info.id) == null &&
        _media.canAutoDownload(info)) {
      _withdraw = _queue?.enqueueGallery(info);
    }
  }

  bool _allowed(MediaInfo info) =>
      !info.isDraft &&
      !info.isExpired(DateTime.now()) &&
      info.size <= _media.maxBytes;

  Future<void> _load(MediaGalleryItem item, _CachedPage page) async {
    try {
      // Keep the bubble's guard against reading multi-gigabyte "images".
      if (page.info != null && page.info!.size > 50 * 1024 * 1024) {
        throw StateError('size');
      }
      final inline = item is InlineImageItem ? item.attachment : null;
      page.caption = inline?.caption;
      final bytes =
          inline?.bytes ?? widget.bytes ?? await _media.bytesOf(page.info!);
      if (!mounted || _cache[item.messageId] != page) return;
      final image = page.image = ResizeImage(
        MemoryImage(bytes!),
        width: _width,
        allowUpscaling: false,
      );
      MediaImageCache.retain(image);
      if (item.messageId != _selected) {
        unawaited(precacheImage(image, context, onError: (_, _) {}));
      }
    } catch (_) {
      page.failed = true;
    }
    if (mounted && _cache[item.messageId] == page) setState(() {});
  }

  VideoPlayerController? _player;
  Future<void> _released = Future.value();
  bool _loading = false;
  bool _failed = false;
  int _generation = 0;

  // Invalidate pending reads immediately. A subsequent Play waits for the
  // previous platform controller to be fully released before creating one.
  void _releasePlayer() {
    _generation++;
    _loading = false;
    _failed = false;
    final player = _player;
    _player = null;
    if (player != null) _released = _closePlayer(player);
  }

  Future<void> _closePlayer(VideoPlayerController player) async {
    try {
      await player.pause();
    } catch (_) {}
    try {
      await player.dispose();
    } catch (_) {}
  }

  Future<void> _toggle() async {
    final item = _session.current;
    if (_closing ||
        _loading ||
        item is! RelayMediaItem ||
        item.info.kind != MediaKind.video ||
        !_local(item.info) ||
        !MediaDevice.instance.inAppVideo) {
      return;
    }
    final generation = _generation;
    try {
      final existing = _player;
      if (existing != null) {
        await (existing.value.isPlaying ? existing.pause() : existing.play());
        return;
      }
      _loading = true;
      _failed = false;
      await _released;
      if (generation != _generation) return;
      setState(() {});
      final path = await _media.pathOf(item.info);
      final bytes = path == null ? await _media.bytesOf(item.info) : null;
      if (generation != _generation) return;
      final player = _player = widget.videoFactory(
        path: path,
        bytes: bytes,
        mime: item.info.mime,
      );
      await player.initialize();
      if (generation != _generation) return;
      setState(() => _loading = false);
      await player.play();
    } catch (_) {
      if (generation == _generation) {
        _releasePlayer();
        setState(() => _failed = true);
      }
    }
  }

  void _close() {
    _closing = true;
    _withdraw?.call();
    _withdraw = null;
    _timer?.cancel();
    _releasePlayer();
  }

  @override
  void dispose() {
    _close();
    _media.removeListener(_progress);
    _session.dispose();
    _owned?.dispose();
    _pages.dispose();
    _trim({});
    super.dispose();
  }

  Future<void> _share(BuildContext button, MediaGalleryItem item) async {
    if (item is InlineImageItem) {
      return shareAttachment(button, item.attachment);
    }
    final info = (item as RelayMediaItem).info;
    final box = button.findRenderObject() as RenderBox;
    final origin = box.localToGlobal(Offset.zero) & box.size;
    try {
      final path = await _media.pathOf(info);
      final file = path == null
          ? XFile.fromData(
              widget.bytes ?? (await _media.bytesOf(info))!,
              name: info.name,
              mimeType: info.mime,
            )
          : XFile(path, name: info.name, mimeType: info.mime);
      await SharePlus.instance.share(
        ShareParams(
          files: [file],
          fileNameOverrides: [info.name],
          sharePositionOrigin: origin,
        ),
      );
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.l10n.chatImageShareFailed)),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final item = _session.current;
    if (item == null) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(l.mediaGalleryEmpty)),
      );
    }
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final desktop =
        kIsWeb ||
        !{
          TargetPlatform.android,
          TargetPlatform.iOS,
        }.contains(defaultTargetPlatform);
    final local =
        item is InlineImageItem || _local((item as RelayMediaItem).info);
    final caption = item is InlineImageItem
        ? _cache[item.messageId]?.caption
        : (item as RelayMediaItem).info.caption;
    final material = MaterialLocalizations.of(context);
    final sender = item.senderId.isEmpty
        ? ''
        : widget.gallery?.sender(item.senderId) ?? item.senderId;
    final date = material.formatCompactDate(item.createdAt.toLocal());
    return PopScope(
      onPopInvokedWithResult: (popped, _) {
        if (popped) _close();
      },
      child: CallbackShortcuts(
        bindings: {
          for (final key in [
            LogicalKeyboardKey.arrowLeft,
            LogicalKeyboardKey.pageUp,
          ])
            SingleActivator(key): rtl ? _session.next : _session.previous,
          for (final key in [
            LogicalKeyboardKey.arrowRight,
            LogicalKeyboardKey.pageDown,
          ])
            SingleActivator(key): rtl ? _session.previous : _session.next,
          const SingleActivator(LogicalKeyboardKey.home): _session.first,
          const SingleActivator(LogicalKeyboardKey.end): _session.last,
          const SingleActivator(LogicalKeyboardKey.escape): () =>
              Navigator.maybePop(context),
          const SingleActivator(LogicalKeyboardKey.space): _toggle,
        },
        child: Focus(
          autofocus: true,
          child: Scaffold(
            backgroundColor: Colors.black,
            appBar: AppBar(
              backgroundColor: Colors.black,
              foregroundColor: Colors.white,
              title: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(item.name, overflow: TextOverflow.ellipsis, maxLines: 1),
                  if (sender.isNotEmpty)
                    Text(
                      '$sender · $date',
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.white70,
                      ),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                ],
              ),
              actions: [
                Text(
                  '${_index + 1} / ${_items.length}',
                  textDirection: TextDirection.ltr,
                  style: const TextStyle(color: Colors.white),
                ),
                IconButton(
                  tooltip: item is InlineImageItem
                      ? l.commonSave
                      : l.mediaSaveToDevice,
                  icon: const Icon(Icons.download_rounded),
                  onPressed: !local
                      ? null
                      : () => item is InlineImageItem
                            ? saveAttachment(context, item.attachment)
                            : saveMediaToDevice(
                                context,
                                (item as RelayMediaItem).info,
                                _media,
                              ),
                ),
                Builder(
                  builder: (button) => IconButton(
                    tooltip: l.commonShare,
                    icon: const Icon(Icons.ios_share_rounded),
                    onPressed: local ? () => _share(button, item) : null,
                  ),
                ),
              ],
            ),
            body: SafeArea(
              child: Column(
                children: [
                  Expanded(
                    child: Stack(
                      children: [
                        PageView.builder(
                          controller: _pages,
                          itemCount: _items.length,
                          physics: _zoom
                              ? const NeverScrollableScrollPhysics()
                              : null,
                          onPageChanged: (i) {
                            _swiping = true;
                            _session.select(i);
                            _swiping = false;
                          },
                          itemBuilder: (context, i) {
                            final page = _items[i];
                            return KeyedSubtree(
                              key: ValueKey(page.messageId),
                              child: _page(page, i == _index),
                            );
                          },
                        ),
                        if (desktop && _items.length > 1)
                          for (final next in [false, true])
                            Align(
                              alignment: next
                                  ? AlignmentDirectional.centerEnd
                                  : AlignmentDirectional.centerStart,
                              child: IconButton.filledTonal(
                                tooltip: next
                                    ? material.nextPageTooltip
                                    : material.previousPageTooltip,
                                onPressed: next
                                    ? (_index + 1 < _items.length
                                          ? _session.next
                                          : null)
                                    : (_index > 0 ? _session.previous : null),
                                icon: Icon(
                                  next
                                      ? Icons.chevron_right
                                      : Icons.chevron_left,
                                  semanticLabel: next
                                      ? material.nextPageTooltip
                                      : material.previousPageTooltip,
                                ),
                              ),
                            ),
                      ],
                    ),
                  ),
                  if (caption != null && caption.isNotEmpty)
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: MediaQuery.sizeOf(context).height * .25,
                      ),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          caption,
                          style: const TextStyle(color: Colors.white),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _page(MediaGalleryItem item, bool active) {
    final cached = _cache[item.messageId];
    if (item is RelayMediaItem) {
      if (cached == null) return _remote(item.info);
      if (item.info.kind == MediaKind.video) return _video(item.info, active);
    }
    if (cached?.failed == true) {
      return const Center(
        child: Icon(
          Icons.broken_image_outlined,
          color: Colors.white54,
          size: 64,
        ),
      );
    }
    final image = cached?.image;
    if (image == null) return const Center(child: CircularProgressIndicator());
    return _ZoomImage(
      image: image,
      active: active,
      label: context.l10n.chatImageSemantics(item.name),
      onZoom: (zoom) {
        if (_selected == item.messageId && _zoom != zoom) {
          setState(() => _zoom = zoom);
        }
      },
    );
  }

  Widget _preview(MediaInfo info, {bool blur = false}) {
    final bytes = info.thumbnail;
    if (bytes == null) return const SizedBox.shrink();
    final image = ScopedMediaImage(
      Image.memory(
        bytes,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => const SizedBox.shrink(),
      ),
    );
    return blur
        ? ImageFiltered(
            imageFilter: ImageFilter.blur(sigmaX: 5, sigmaY: 5),
            child: image,
          )
        : image;
  }

  Widget _remote(MediaInfo info) {
    final l = context.l10n;
    final progress = _media.downloadOf(info.id);
    final phase = progress?.phase;
    final expired =
        info.isExpired(DateTime.now()) || phase == MediaPhase.expired;
    const white = TextStyle(color: Colors.white);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: _preview(info, blur: true)),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(formatMediaSize(info.size), style: white),
          ),
          if (expired)
            Text(l.mediaExpired, style: white)
          else if (info.isDraft)
            Text(l.mediaUploading(0), style: white)
          else if (info.size > _media.maxBytes)
            Text(
              l.mediaTooLarge(formatMediaSize(_media.maxBytes)),
              style: white,
            )
          else if (phase == MediaPhase.downloading ||
              _media.isLocal(info) == null)
            SizedBox(
              width: 200,
              child: LinearProgressIndicator(value: progress?.fraction),
            )
          else ...[
            if (phase == MediaPhase.damaged) Text(l.mediaDamaged, style: white),
            FilledButton.icon(
              icon: const Icon(Icons.download),
              label: Text(phase == null ? l.mediaDownload : l.mediaRetry),
              onPressed: () {
                if (!_allowed(info)) return;
                _withdraw?.call();
                _withdraw = null;
                _attempted = true;
                unawaited(_media.download(info));
              },
            ),
          ],
        ],
      ),
    );
  }

  Widget _video(MediaInfo info, bool active) {
    final l = context.l10n;
    final player = _player;
    if (active && _loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (active && player != null) {
      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Flexible(
            child: AspectRatio(
              aspectRatio: player.value.aspectRatio,
              child: VideoPlayer(player),
            ),
          ),
          VideoProgressIndicator(player, allowScrubbing: true),
          ValueListenableBuilder(
            valueListenable: player,
            builder: (_, value, _) => IconButton(
              color: Colors.white,
              iconSize: 40,
              tooltip: value.isPlaying ? l.mediaPause : l.mediaPlay,
              icon: Icon(
                value.isPlaying
                    ? Icons.pause_rounded
                    : Icons.play_arrow_rounded,
              ),
              onPressed: _toggle,
            ),
          ),
        ],
      );
    }
    final system = !MediaDevice.instance.inAppVideo;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: _preview(info)),
          if (active && _failed)
            Text(
              l.mediaPlaybackFailed,
              style: const TextStyle(color: Colors.white),
            ),
          FilledButton.icon(
            icon: const Icon(Icons.play_arrow),
            label: Text(system ? l.mediaSystemPlayer : l.mediaPlay),
            onPressed: !active
                ? null
                : system
                ? () => openMediaWithSystem(context, info, _media)
                : _toggle,
          ),
        ],
      ),
    );
  }
}

class _ZoomImage extends StatefulWidget {
  const _ZoomImage({
    required this.image,
    required this.active,
    required this.label,
    required this.onZoom,
  });
  final ResizeImage image;
  final bool active;
  final String label;
  final ValueChanged<bool> onZoom;
  @override
  State<_ZoomImage> createState() => _ZoomImageState();
}

class _ZoomImageState extends State<_ZoomImage> {
  late final _transform = TransformationController()..addListener(_changed);
  Offset _tap = Offset.zero;
  bool get _zoomed => _transform.value.getMaxScaleOnAxis() > 1.01;
  void _changed() {
    if (widget.active) widget.onZoom(_zoomed);
  }

  @override
  void didUpdateWidget(_ZoomImage old) {
    super.didUpdateWidget(old);
    if (!widget.active && old.active) _transform.value = Matrix4.identity();
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    onDoubleTapDown: (d) => _tap = d.localPosition,
    onDoubleTap: () => _transform.value = _zoomed
        ? Matrix4.identity()
        : (Matrix4.identity()
            ..translateByDouble(-1.5 * _tap.dx, -1.5 * _tap.dy, 0, 1)
            ..scaleByDouble(2.5, 2.5, 1, 1)),
    child: InteractiveViewer(
      transformationController: _transform,
      maxScale: 6,
      panEnabled: _zoomed,
      child: Center(
        child: Image(
          image: widget.image,
          key: const ValueKey('image-attachment-full'),
          fit: BoxFit.contain,
          semanticLabel: widget.label,
          errorBuilder: (_, _, _) => const Icon(
            Icons.broken_image_outlined,
            color: Colors.white54,
            size: 64,
          ),
        ),
      ),
    ),
  );
}

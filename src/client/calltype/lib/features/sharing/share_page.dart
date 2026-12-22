import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../l10n/l10n.dart';
import '../../shared/models/member_names.dart';
import '../../shared/widgets/avatar.dart';
import '../chat/attachment_media.dart';
import '../chat/attachment_sheet.dart';
import '../chat/image_compression.dart';
import '../chat/photo_send_preview.dart';
import '../contacts/contacts_controller.dart';
import '../privacy/block_controller.dart';
import 'share_intake.dart';
import 'share_send_service.dart';

class ShareTarget {
  const ShareTarget(this.id, this.title, {this.direct = false, this.handle});
  final String id;
  final String title;
  final bool direct;
  final String? handle;
}

class SharePage extends StatefulWidget {
  const SharePage({
    super.key,
    required this.payload,
    required this.session,
    required this.targets,
    required this.open,
    required this.send,
    required this.cancel,
    this.restored,
    this.draft,
    this.saveDraft,
    this.initialTarget,
    this.retry,
  });
  final VoidCallback? retry;
  final SharedPayload payload;
  final ShareSession session;
  final Stream<ShareTarget> Function() targets;
  final Future<PickedMedia> Function(SharedItem) open;
  final Future<void> Function(ShareReview) send;
  final Future<void> Function() cancel;
  final ShareReview? restored;
  final ShareReview? draft;
  final Future<void> Function(ShareReview)? saveDraft;
  final ShareTarget? initialTarget;
  @override
  State<SharePage> createState() => _SharePageState();
}

class _SharePageState extends State<SharePage> {
  late ShareTarget? _target = widget.initialTarget;
  late final _items = [...?_snapshot?.items];
  late final _resized = {...?_snapshot?.resized};
  final _targets = <ShareTarget>[];
  final _text = TextEditingController();
  final _caption = TextEditingController();
  StreamSubscription<ShareTarget>? _subscription;
  bool _busy = false, _loading = false, _failed = false;
  bool _scanFailed = false;
  String _query = '';
  ShareReview? get _snapshot => widget.restored ?? widget.draft;
  bool get _fixed => widget.restored != null;
  bool get _current {
    if (!mounted) return false;
    try {
      widget.session.check();
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  void initState() {
    super.initState();
    final payload = widget.payload;
    final saved = _snapshot;
    if (saved == null) {
      _items.addAll(List.generate(payload.items.length, (i) => i));
    }
    final asCaption = _items.isNotEmpty && payload.text.length <= 4096;
    _text.text = saved?.text ?? (asCaption ? '' : payload.text);
    _caption.text = saved?.caption ?? (asCaption ? payload.text : '');
    if (_fixed && saved != null) {
      _target ??= ShareTarget(saved.conversationId, saved.conversationId);
    }
    if (_target == null && payload.error == null) _load();
  }

  void _load() {
    if (!mounted || !_current) return;
    _loading = true;
    if (!_scanFailed) _targets.clear();
    _scanFailed = false;
    _subscription = widget.targets().listen(
      (target) {
        if (_current) setState(() => _targets.add(target));
      },
      onError: (Object _) {
        if (_current) setState(() => _scanFailed = true);
      },
      onDone: () {
        if (_current) setState(() => _loading = false);
      },
    );
  }

  @override
  void dispose() {
    _subscription?.cancel();
    _text.dispose();
    _caption.dispose();
    super.dispose();
  }

  ShareReview _review() => ShareReview(
    conversationId: _target?.id ?? '',
    text: _text.text,
    caption: _caption.text,
    items: _items,
    resized: _resized.toList(),
  );

  void _edit(VoidCallback change) {
    if (!_current || _fixed || _busy) return;
    setState(change);
    unawaited(_save());
  }

  Future<void> _save() async {
    try {
      await widget.saveDraft?.call(_review());
    } catch (_) {
      if (_current) setState(() => _failed = true);
    }
  }

  Future<void> _finish({bool cancel = false}) async {
    if (!_current || _busy) return;
    final navigator = Navigator.of(context, rootNavigator: true);
    setState(() => _busy = true);
    try {
      if (cancel) {
        await widget.cancel();
      } else {
        await widget.send(widget.restored ?? _review());
      }
      if (_current) navigator.pop(true);
    } catch (_) {
      if (!mounted || !_current) return;
      final messenger = ScaffoldMessenger.of(context);
      messenger.showSnackBar(
        SnackBar(
          content: Text(context.l10n.shareFailed),
          action: widget.retry == null
              ? null
              : SnackBarAction(
                  label: context.l10n.commonRetry,
                  onPressed: widget.retry!,
                ),
        ),
      );
      navigator.pop(false);
    }
  }

  Future<void> _resize(int i) async {
    if (!_current || _busy || _fixed) return;
    if (_resized.contains(i)) {
      _edit(() => _resized.remove(i));
      return;
    }
    setState(() => _busy = true);
    try {
      final original = await widget.open(widget.payload.items[i]);
      if (!mounted || !_current) return;
      final photo = await resizedPhoto(original);
      if (!mounted || !_current) return;
      final bytes = await photo.readAsBytes();
      if (!mounted || !_current) return;
      final result = await Navigator.of(context).push<PhotoSendResult>(
        MaterialPageRoute(
          builder: (_) => PhotoSendPreview(
            resizeOnly: true,
            photos: [
              PreparedPhoto(name: photo.name, bytes: bytes, decoded: true),
            ],
          ),
        ),
      );
      if (_current && result != null) {
        _resized.add(i);
        unawaited(_save());
      }
    } catch (_) {
      if (_current) setState(() => _failed = true);
    } finally {
      if (_current) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_current) return const SizedBox.shrink();
    final l = context.l10n;
    final target = _target;
    final invalid =
        utf8.encode(_text.text).length > maxShareTextBytes ||
        _caption.text.length > 4096 ||
        (_items.isEmpty && _text.text.trim().isEmpty);
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          leading:
              target == null ||
                  _fixed ||
                  (widget.initialTarget != null && widget.draft == null)
              ? null
              : BackButton(
                  onPressed: () {
                    if (_busy || !_current) return;
                    _edit(() {
                      _target = null;
                      _query = '';
                      if (_subscription == null) {
                        _load();
                      } else {
                        _subscription!.resume();
                      }
                    });
                  },
                ),
          title: Text(target?.title ?? l.shareSendTo),
          actions: [
            TextButton(
              onPressed: _busy ? null : () => _finish(cancel: true),
              child: Text(l.commonCancel),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              if (_busy || (_loading && target == null))
                const LinearProgressIndicator(),
              if (_failed ||
                  (target == null && _scanFailed) ||
                  widget.payload.error != null)
                Text(
                  l.shareFailed,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (widget.payload.error == null)
                Expanded(
                  child: AbsorbPointer(
                    absorbing: _busy,
                    child: target == null
                        ? _chooser()
                        : ListView(
                            padding: const EdgeInsets.all(12),
                            children: [
                              for (final (position, i) in _items.indexed)
                                _file(i, position),
                              if (_items.isNotEmpty)
                                TextField(
                                  controller: _caption,
                                  readOnly: _fixed,
                                  maxLines: 3,
                                  minLines: 1,
                                  decoration: InputDecoration(
                                    labelText: l.chatPhotoCaptionHint,
                                    counterText: '${_caption.text.length}/4096',
                                  ),
                                  onChanged: (_) => _edit(() {}),
                                ),
                              TextField(
                                controller: _text,
                                readOnly: _fixed,
                                maxLines: 6,
                                minLines: 1,
                                decoration: InputDecoration(
                                  labelText: l.chatInputHint,
                                  counterText:
                                      '${utf8.encode(_text.text).length}/65536 B',
                                ),
                                onChanged: (_) => _edit(() {}),
                              ),
                              FilledButton.icon(
                                icon: const Icon(Icons.send_rounded),
                                onPressed: _busy || invalid
                                    ? null
                                    : () => _finish(),
                                label: Text(
                                  _fixed ? l.shareRemaining : l.chatInputSend,
                                ),
                              ),
                            ],
                          ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chooser() {
    final l = context.l10n;
    final names = context.watch<LiveMemberNames?>()?.names;
    final contacts = context.watch<ContactsController?>();
    final blocks = context.watch<BlockController?>();
    final rows = <Widget>[];
    for (final target in _targets) {
      if (target.direct && blocks?.isBlocked(target.id) == true) continue;
      final peer = target.direct ? contacts?.peerProfile(target.id) : null;
      final handle = peer?.handle ?? target.handle;
      final title = target.direct
          ? names?.nickname(target.id) ??
                peer?.displayName ??
                (target.title == target.id ? handle : null) ??
                target.title
          : target.title;
      if (![
        title,
        ?peer?.displayName,
        ?handle,
      ].any((s) => s.toLowerCase().contains(_query))) {
        continue;
      }
      rows.add(
        ListTile(
          leading: target.direct
              ? UserAvatar(identityId: target.id, name: title)
              : const Icon(Icons.groups_outlined),
          title: Text(title),
          subtitle: handle == null || handle == title ? null : Text(handle),
          onTap: () {
            if (!mounted || !_current) return;
            _subscription?.pause();
            _edit(
              () => _target = ShareTarget(
                target.id,
                title,
                direct: target.direct,
                handle: handle,
              ),
            );
          },
        ),
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: TextField(
            decoration: InputDecoration(
              hintText: l.shareSearch,
              prefixIcon: const Icon(Icons.search),
            ),
            onChanged: (s) => setState(() => _query = s.trim().toLowerCase()),
          ),
        ),
        if (!_loading && (rows.isEmpty || _scanFailed)) ...[
          if (rows.isEmpty) Text(l.chatListEmpty),
          TextButton(
            onPressed: () => setState(_load),
            child: Text(l.commonRetry),
          ),
        ],
        Expanded(child: ListView(children: rows)),
      ],
    );
  }

  Widget _file(int i, int position) {
    final l = context.l10n;
    final item = widget.payload.items[i];
    final image =
        item.size <= 16 * 1024 * 1024 &&
        (item.mime.startsWith('image/') || isImageAttachmentName(item.name));
    void move(int delta) => _edit(() {
      _items.removeAt(position);
      _items.insert(position + delta, i);
    });
    return Card(
      key: ValueKey(i),
      child: Column(
        children: [
          ListTile(
            title: Text(item.name),
            subtitle: Text(context.l10n.sizeBytes(item.size)),
            leading: image
                ? _Thumbnail(
                    key: ValueKey(_resized.contains(i)),
                    item: item,
                    open: widget.open,
                    session: widget.session,
                    resized: _resized.contains(i),
                  )
                : const Icon(Icons.insert_drive_file_outlined),
          ),
          if (!_fixed)
            Wrap(
              children: [
                if (image)
                  FilterChip(
                    label: Text(l.shareResize),
                    selected: _resized.contains(i),
                    onSelected: (_) => _resize(i),
                  ),
                IconButton(
                  tooltip: l.spaceMoveUp,
                  onPressed: position == 0 ? null : () => move(-1),
                  icon: const Icon(Icons.arrow_upward),
                ),
                IconButton(
                  tooltip: l.spaceMoveDown,
                  onPressed: position == _items.length - 1
                      ? null
                      : () => move(1),
                  icon: const Icon(Icons.arrow_downward),
                ),
                IconButton(
                  tooltip: l.devicesRemove,
                  icon: const Icon(Icons.close),
                  onPressed: () => _edit(() {
                    _items.remove(i);
                    _resized.remove(i);
                    if (_items.isEmpty && _caption.text.isNotEmpty) {
                      _text.text = [
                        _caption.text,
                        if (_text.text.isNotEmpty) _text.text,
                      ].join('\n');
                      _caption.clear();
                    }
                  }),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _Thumbnail extends StatefulWidget {
  const _Thumbnail({
    super.key,
    required this.item,
    required this.open,
    required this.session,
    required this.resized,
  });
  final SharedItem item;
  final Future<PickedMedia> Function(SharedItem) open;
  final ShareSession session;
  final bool resized;
  @override
  State<_Thumbnail> createState() => _ThumbnailState();
}

class _ThumbnailState extends State<_Thumbnail> {
  late final _image = _load();
  Future<Widget> _load() async {
    widget.session.check();
    var file = await widget.open(widget.item);
    widget.session.check();
    if (!mounted) return const SizedBox.shrink();
    if (widget.resized) file = await resizedPhoto(file);
    if (!mounted) return const SizedBox.shrink();
    widget.session.check();
    final bytes = await file.readAsBytes();
    if (!mounted) return const SizedBox.shrink();
    widget.session.check();
    return Image.memory(
      bytes,
      cacheWidth: 96,
      fit: BoxFit.cover,
      errorBuilder: (_, _, _) => const Icon(Icons.broken_image),
    );
  }

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 48,
    child: FutureBuilder<Widget>(
      future: _image,
      builder: (_, s) => s.data ?? const Icon(Icons.image_outlined),
    ),
  );
}

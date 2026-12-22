import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../l10n/l10n.dart';
import '../../shared/widgets/avatar.dart';
import '../chat/attachment_media.dart';
import 'profile_api.dart';
import 'profile_image.dart';
import 'profile_service.dart';

class ProfileEditor extends StatefulWidget {
  const ProfileEditor({
    super.key,
    required this.identityId,
    required this.name,
    this.pick,
  });
  final String identityId;
  final String name;
  final Future<PickedMedia?> Function()? pick;
  @override
  State<ProfileEditor> createState() => _ProfileEditorState();
}

class _ProfileEditorState extends State<ProfileEditor> {
  bool _busy = false;
  bool? _pending;
  bool _exists = false;
  int _revision = 0;
  Object? _error;
  Uint8List? _source, _preview;
  double _x = .5, _y = .5, _zoom = 1;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final service = context.watch<ProfileService?>();
    if (service != null) _refresh(service);
  }

  Future<void> _refresh(ProfileService service) async {
    final revision = ++_revision;
    try {
      final pending = await service.hasPending();
      final own = await service.own();
      if (!mounted || revision != _revision) return;
      setState(() {
        _pending = pending;
        _exists = own?.grant.avatarId != null;
        if (pending) _clear();
      });
    } catch (error) {
      if (mounted && revision == _revision) {
        setState(() {
          _pending = null;
          _error = error;
        });
      }
    }
  }

  void _clear() {
    _source = _preview = null;
    _x = _y = .5;
    _zoom = 1;
  }

  Future<void> _run(Future<void> Function(ProfileService) action) async {
    if (_busy) return;
    final service = context.read<ProfileService>();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (service.self() != widget.identityId) {
        throw StateError('Identity changed');
      }
      await action(service);
    } catch (error) {
      _error = error;
      if (error is ProfileConflict) _clear();
    } finally {
      if (mounted) await _refresh(service);
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pick(ProfileService service) async {
    final media = AttachmentMedia.instance;
    final file = widget.pick != null
        ? await widget.pick!()
        : AttachmentMedia.isMobile
        ? await media.pickGalleryImage()
        : (await media.pickImageFiles(multiple: false)).firstOrNull;
    if (file == null || !mounted) return;
    if (await file.length() > 16 * 1024 * 1024) throw const FormatException();
    final source = await file.readAsBytes();
    final preview = await compute(profilePreview, source);
    if (!mounted || service.self() != widget.identityId) return;
    _source = source;
    _preview = preview;
  }

  @override
  Widget build(BuildContext context) {
    if (context.read<ProfileService?>() == null) return const SizedBox.shrink();
    final l = context.l10n;
    final error = switch (_error) {
      null => null,
      ProfileConflict() => l.profileConflict,
      FormatException() => l.channelImageFailed,
      DioException e when e.response?.statusCode == 429 => l.spaceRateLimit,
      _ => l.profileFailed,
    };
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          UserAvatar(
            identityId: widget.identityId,
            name: widget.name,
            radius: 42,
          ),
          Text(l.profilePhoto, style: Theme.of(context).textTheme.titleMedium),
          if (_busy || (_pending == null && error == null))
            const LinearProgressIndicator(),
          if (error != null)
            Text(
              error,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (_pending == true) Text(l.profilePending),
          if (!_busy && _pending == null && error != null)
            TextButton(
              onPressed: () => _run((_) async {}),
              child: Text(l.commonRetry),
            ),
          if (_pending == true)
            Wrap(
              children: [
                FilledButton(
                  onPressed: _busy ? null : () => _run((s) => s.retryPending()),
                  child: Text(l.commonRetry),
                ),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => _run((s) => s.discardPending()),
                  child: Text(l.shareDiscard),
                ),
              ],
            )
          else if (_preview case final preview?) ...[
            SizedBox.square(
              dimension: 220,
              child: ClipRect(
                child: GestureDetector(
                  onPanUpdate: _busy
                      ? null
                      : (d) => setState(() {
                          _x = (_x - d.delta.dx / 220).clamp(0, 1);
                          _y = (_y - d.delta.dy / 220).clamp(0, 1);
                        }),
                  child: Transform.scale(
                    scale: _zoom,
                    alignment: Alignment(2 * _x - 1, 2 * _y - 1),
                    child: Image.memory(
                      preview,
                      fit: BoxFit.cover,
                      alignment: Alignment(2 * _x - 1, 2 * _y - 1),
                    ),
                  ),
                ),
              ),
            ),
            Slider(
              min: 1,
              max: 5,
              value: _zoom,
              label: '${_zoom.toStringAsFixed(1)}×',
              onChanged: _busy ? null : (v) => setState(() => _zoom = v),
            ),
            Wrap(
              children: [
                FilledButton(
                  onPressed: _busy || _pending != false
                      ? null
                      : () => _run((s) async {
                          final cropped = await compute(cropProfileImage, (
                            _source!,
                            _x,
                            _y,
                            _zoom,
                          ));
                          if (!mounted || widget.identityId != s.self()) return;
                          await s.setPhoto(cropped);
                          _clear();
                        }),
                  child: Text(l.commonSave),
                ),
                TextButton(
                  onPressed: _busy ? null : () => setState(_clear),
                  child: Text(l.commonCancel),
                ),
              ],
            ),
          ] else if (_pending == false)
            Wrap(
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.add_a_photo_outlined),
                  onPressed: _busy ? null : () => _run(_pick),
                  label: Text(l.chatAttachPhoto),
                ),
                if (_exists)
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => _run((s) => s.removePhoto()),
                    child: Text(l.chatPhotoPreviewRemove),
                  ),
              ],
            ),
          Text(l.profileAudience, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }
}

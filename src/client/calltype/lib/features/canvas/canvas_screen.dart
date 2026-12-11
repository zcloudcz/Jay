import 'dart:async';
import 'dart:convert';

import 'package:calltype_core/messaging/canvas.dart';
import 'package:calltype_core/spaces/canvas_reader.dart';
import 'package:calltype_core/spaces/canvas_service.dart';
import 'package:calltype_core/spaces/space_api.dart' show SpaceSettings;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';

import '../../l10n/l10n.dart';
import '../spaces/space_controller.dart';
import '../spaces/space_forms.dart' show memberTitle;
import '../spaces/space_ui.dart' show channelTitle, spaceIsRemoved;
import 'canvas_controller.dart';
import 'canvas_markdown.dart';

Future<void> openCanvas(
  BuildContext context, {
  required String spaceId,
  String? channelId,
}) async {
  final spaces = context.read<SpaceController>();
  final service = spaces.canvas;
  final identity = spaces.service?.selfIdentityId;
  final detail = spaces.detail(spaceId);
  if (service == null ||
      identity == null ||
      detail == null ||
      spaceIsRemoved(spaces, spaceId)) {
    return;
  }
  final row = detail.channels
      .where((row) => row.groupId == channelId)
      .firstOrNull;
  if (channelId != null && row?.isMember != true) return;
  final l = context.l10n;
  final space = CanvasController(
    service: service,
    spaceId: spaceId,
    scopeId: spaceId,
  );
  final channel = channelId == null
      ? null
      : CanvasController(
          service: service,
          spaceId: spaceId,
          scopeId: channelId,
        );
  // The route owns the controllers through its exit transition.
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => CanvasScreen(
        space: space,
        identityId: identity,
        spaceName: detail.state?.name ?? l.spacePlaceholder,
        channel: channel,
        channelName: row == null ? null : channelTitle(l, row),
        membershipChanges: spaces,
        canReadScope: (scope) =>
            !spaceIsRemoved(spaces, spaceId) &&
            (scope == spaceId ||
                spaces
                        .detail(spaceId)
                        ?.channels
                        .any((row) => row.groupId == scope && row.isMember) ==
                    true),
        rotationPending: (scope) {
          final live = spaces.detail(spaceId);
          return scope == spaceId
              ? live?.rekeyPending == true
              : live?.channels.any(
                      (row) => row.groupId == scope && row.rekeyPending,
                    ) ==
                    true;
        },
        editPolicy: (scope) {
          final live = spaces.detail(spaceId);
          return live?.channels.any(
                    (row) => row.groupId == scope && row.archived,
                  ) ==
                  true
              ? null
              : live?.settings;
        },
        editorName: (id) {
          final live = spaces.detail(spaceId);
          final member = [
            ...?live?.people,
            ...?live?.bots,
          ].where((member) => member.identityId == id).firstOrNull;
          return member == null ? id : memberTitle(l, member);
        },
        disposeControllers: true,
      ),
    ),
  );
}

class CanvasScreen extends StatefulWidget {
  const CanvasScreen({
    super.key,
    required this.space,
    required this.spaceName,
    required this.identityId,
    this.channel,
    this.channelName,
    this.editorName,
    this.membershipChanges,
    this.canReadScope,
    this.rotationPending,
    this.editPolicy,
    this.disposeControllers = false,
  });

  final CanvasController space;
  final String identityId;
  final String spaceName;
  final CanvasController? channel;
  final String? channelName;
  final String Function(String)? editorName;
  final Listenable? membershipChanges;
  final bool Function(String)? canReadScope;
  final bool Function(String)? rotationPending;
  final SpaceSettings? Function(String)? editPolicy;
  final bool disposeControllers;

  @override
  State<CanvasScreen> createState() => _CanvasScreenState();
}

class _CanvasScreenState extends State<CanvasScreen> {
  late CanvasController _canvas;
  final _opened = <CanvasController>{};
  final _text = TextEditingController();
  final _note = TextEditingController();
  bool _editing = false;
  bool _preview = false;
  bool _busy = false;
  bool _failed = false;
  bool _closing = false;
  bool _hadAccess = false;

  bool get _readable =>
      (widget.canReadScope?.call(_canvas.scopeId) ?? true) &&
      !(_canvas.lastRead == CanvasReadStatus.refused &&
          _canvas.view?.version == 0);

  bool _rotationPending(CanvasView view) =>
      widget.rotationPending?.call(view.scopeId) ?? view.rekeyPending;

  @override
  void initState() {
    super.initState();
    _canvas = widget.channel ?? widget.space;
    _canvas.addListener(_updated);
    widget.membershipChanges?.addListener(_updated);
    unawaited(_open());
  }

  Future<void> _open() =>
      _run(_opened.add(_canvas) ? _canvas.open : _canvas.refresh);

  void _updated() {
    if (!mounted) return;
    if (_readable && _canvas.view?.canEdit == true) {
      _hadAccess = true;
    } else if (_hadAccess) {
      // A revoked editor must not retain old plaintext in the input widgets.
      _editing = false;
      _text.clear();
      _note.clear();
    }
    setState(() {});
  }

  Future<bool> _run(Future<void> Function() action) async {
    if (_busy) return false;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      await action();
      return true;
    } catch (_) {
      if (mounted) setState(() => _failed = true);
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _select(CanvasController next) {
    if (_busy || _editing || next == _canvas) return;
    _canvas.removeListener(_updated);
    setState(() {
      _canvas = next;
      _hadAccess = false;
    });
    _canvas.addListener(_updated);
    unawaited(_open());
  }

  Future<void> _edit(CanvasView view, {String? replacement}) async {
    if (!_readable) return;
    // Capture the base version before the user types so a background sync
    // cannot silently make their draft overwrite the next revision.
    if (!view.hasDraft) {
      var stale = false;
      final started = await _run(() async {
        await _canvas.saveDraft(view.text);
        final actualBase = _canvas.view?.draftBaseVersion;
        if (actualBase != null && actualBase != view.version) {
          // A sync advanced the stored revision before the draft transaction.
          // Reopen against the refreshed view instead of rebasing old text.
          stale = true;
          await _canvas.discardDraft();
        }
      });
      if (!started || stale) return;
    }
    if (!mounted || !_readable || _canvas.view?.canEdit != true) return;
    setState(() {
      _text.text = replacement ?? view.draft ?? view.text;
      _note.clear();
      _preview = false;
      _editing = true;
    });
  }

  String? get _summary => _note.text.trim().isEmpty ? null : _note.text.trim();

  CanvasContent get _content => CanvasContent(
    text: _text.text,
    editedAt: DateTime.now().millisecondsSinceEpoch,
    editor: widget.identityId,
    summary: _summary,
  );

  Future<void> _save(CanvasView view) async {
    if (!_readable || _rotationPending(view)) return;
    await _run(() async {
      if (view.conflict == null) await _canvas.saveDraft(_text.text);
      final result = view.conflict == null
          ? await _canvas.publish(summary: _summary)
          : await _canvas.resolveConflict(_text.text, summary: _summary);
      if (!mounted) return;
      if (result == CanvasSaveResult.saved ||
          result == CanvasSaveResult.mergedAndSaved) {
        setState(() => _editing = false);
      }
    });
  }

  Future<void> _leaveEditor({bool close = false}) async {
    if (_busy || _closing) return;
    final l = context.l10n;
    _closing = true;
    final keep = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l.canvasDraft),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.canvasKeepEditing),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l.canvasDiscard),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l.canvasKeepDraft),
          ),
        ],
      ),
    );
    _closing = false;
    if (!mounted || keep == null) return;
    final ok = await _run(() async {
      if (keep && _canvas.view?.canEdit == true) {
        await _canvas.saveDraft(_text.text);
      } else {
        await _canvas.discardDraft();
      }
    });
    if (!mounted || !ok) return;
    setState(() => _editing = false);
    if (close) Navigator.pop(context);
  }

  @override
  void dispose() {
    _canvas.removeListener(_updated);
    widget.membershipChanges?.removeListener(_updated);
    if (widget.disposeControllers) {
      widget.space.dispose();
      widget.channel?.dispose();
    }
    _text.dispose();
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final view = _canvas.view;
    final channel = identical(_canvas, widget.channel);
    final scopeName = channel
        ? widget.channelName ?? l.spaceChannel
        : widget.spaceName;
    return PopScope(
      canPop: !_editing && !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _editing) unawaited(_leaveEditor(close: true));
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): () {
            unawaited(Navigator.of(context).maybePop());
          },
        },
        child: Scaffold(
          appBar: AppBar(title: Text('${l.canvasTitle} / $scopeName')),
          body: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    if (widget.channel case final other?)
                      Wrap(
                        spacing: 8,
                        children: [
                          ChoiceChip(
                            label: Text(l.canvasSpace),
                            selected: !channel,
                            onSelected: _editing || _busy
                                ? null
                                : (_) => _select(widget.space),
                          ),
                          ChoiceChip(
                            label: Text(l.canvasChannel),
                            selected: channel,
                            onSelected: _editing || _busy
                                ? null
                                : (_) => _select(other),
                          ),
                        ],
                      ),
                    Text(
                      channel ? l.canvasChannelAudience : l.canvasSpaceAudience,
                    ),
                    if (_failed) Text(l.backupErrorUnknown),
                    if (!_readable) ...[
                      Text(l.spaceUnavailable),
                      TextButton(
                        onPressed: _busy ? null : () => _run(_canvas.refresh),
                        child: Text(l.commonRetry),
                      ),
                    ] else if (view == null) ...[
                      if (_busy) const LinearProgressIndicator(),
                      if (!_busy)
                        TextButton(
                          onPressed: _open,
                          child: Text(l.commonRetry),
                        ),
                    ] else ...[
                      if (widget.editPolicy?.call(view.scopeId)
                          case final policy?) ...[
                        Text(
                          // `admins` includes the managers of the
                          // channel for a channel canvas (AC-F4); the
                          // space canvas has none.
                          policy.canvasEdit == 'members'
                              ? l.spaceCanvasMembers
                              : view.spaceId != null &&
                                    view.scopeId != view.spaceId
                              ? l.canvasChannelAdminsEdit
                              : l.canvasAdminsEdit,
                        ),
                        if (policy.botsEditCanvas) Text(l.spaceCanvasBots),
                      ],
                      if (!view.canEdit) Text(l.canvasReadOnly),
                      if (_rotationPending(view)) Text(l.canvasRotation),
                      if (_canvas.lastRead == CanvasReadStatus.offline)
                        Text(l.offlineCached),
                      if (view.state == CanvasState.locked ||
                          view.state == CanvasState.stale ||
                          _canvas.lastRead == CanvasReadStatus.offline)
                        ListTile(
                          title: Text(l.canvasSync),
                          trailing: IconButton(
                            tooltip: l.commonRetry,
                            onPressed: _busy
                                ? null
                                : () => _run(_canvas.refresh),
                            icon: const Icon(Icons.refresh),
                          ),
                        ),
                      if (view.version > 0) ...[
                        Text(
                          _revision(view.version, view.editor, view.editedAt),
                        ),
                        if (view.summary case final summary?) Text(summary),
                      ],
                      if (view.hasDraft) Text(l.canvasDraft),
                      if (_status(view) case final status?)
                        Semantics(liveRegion: true, child: Text(status)),
                      if (view.conflict case final conflict?
                          when view.hasDraft) ...[
                        Text(l.canvasConflict),
                        _comparison(l.canvasCurrent, conflict.theirs),
                        _comparison(l.canvasDraft, conflict.ours),
                      ],
                      if (_busy) const LinearProgressIndicator(),
                      if (_editing && view.canEdit)
                        ..._editor(view)
                      else ...[
                        if (view.text.isEmpty)
                          Text(l.canvasEmpty)
                        else
                          CanvasMarkdown(view.text),
                        if (view.spaceId != null)
                          Text(
                            l.canvasBotContext(
                              NumberFormat.decimalPattern(
                                l.localeName,
                              ).format(view.contextChars),
                            ),
                          ),
                        Wrap(
                          spacing: 8,
                          children: [
                            if (view.canEdit)
                              FilledButton(
                                onPressed: _busy ? null : () => _edit(view),
                                child: Text(l.chatMessageEdit),
                              ),
                            if (view.canEdit &&
                                !view.hasDraft &&
                                view.text.isNotEmpty)
                              TextButton(
                                onPressed: _busy
                                    ? null
                                    : () => _edit(view, replacement: ''),
                                child: Text(l.formClear),
                              ),
                            if (_canvas.versions.isNotEmpty &&
                                view.spaceId != null)
                              TextButton(
                                onPressed: _busy ? null : () => _history(),
                                child: Text(l.canvasVersions),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  String? _status(CanvasView view) {
    final l = context.l10n;
    if (view.state == CanvasState.publishing) return l.canvasSaving;
    if (_canvas.lastResult == CanvasSaveResult.conflict &&
        view.conflict == null) {
      return l.canvasSync;
    }
    return switch (_canvas.lastResult) {
      CanvasSaveResult.saved => l.mediaSaved,
      CanvasSaveResult.mergedAndSaved => l.canvasMerged,
      CanvasSaveResult.notAllowed => l.canvasReadOnly,
      CanvasSaveResult.tooLong => l.canvasTooLong,
      CanvasSaveResult.offline => l.offlineCached,
      CanvasSaveResult.missingKey => l.canvasSync,
      CanvasSaveResult.rekeyPending =>
        _rotationPending(view) ? null : l.canvasRotation,
      _ => null,
    };
  }

  Widget _comparison(String title, String text) => ExpansionTile(
    initiallyExpanded: true,
    title: Text(title),
    children: [SelectableText(text)],
  );

  List<Widget> _editor(CanvasView view) {
    final l = context.l10n;
    final content = _content;
    final tooLong = content.validate() != null;
    final number = NumberFormat.decimalPattern(l.localeName).format;
    return [
      if (_preview)
        CanvasMarkdown(_text.text)
      else
        TextField(
          key: const ValueKey('canvas-editor'),
          controller: _text,
          enabled: !_busy,
          minLines: 5,
          maxLines: 16,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            labelText: l.canvasTitle,
            border: const OutlineInputBorder(),
          ),
        ),
      TextField(
        controller: _note,
        enabled: !_busy,
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(labelText: l.canvasPublishNote),
      ),
      Text(
        l.canvasSizes(
          number(content.encodedBytes),
          number(utf8.encode(content.text).length),
        ),
      ),
      if (tooLong) Text(l.canvasTooLong),
      Wrap(
        spacing: 8,
        children: [
          TextButton(
            onPressed: _busy
                ? null
                : () => setState(() => _preview = !_preview),
            child: Text(_preview ? l.chatMessageEdit : l.canvasPreview),
          ),
          TextButton(
            onPressed: _busy ? null : () => _leaveEditor(),
            child: Text(l.commonCancel),
          ),
          FilledButton(
            onPressed:
                _busy ||
                    tooLong ||
                    _rotationPending(view) ||
                    view.state == CanvasState.locked
                ? null
                : () => _save(view),
            child: Text(view.conflict == null ? l.commonSave : l.canvasResolve),
          ),
        ],
      ),
    ];
  }

  String _revision(int version, String editor, int time) {
    final l = context.l10n;
    final date = DateFormat.yMMMd(
      l.localeName,
    ).add_jm().format(DateTime.fromMillisecondsSinceEpoch(time));
    return l.canvasRevision(
      NumberFormat.decimalPattern(l.localeName).format(version),
      widget.editorName?.call(editor) ?? editor,
      date,
    );
  }

  Future<void> _history() async {
    final l = context.l10n;
    final selected = await showDialog<CanvasVersionEntry>(
      context: context,
      builder: (context) => ListenableBuilder(
        listenable: Listenable.merge([_canvas, widget.membershipChanges]),
        builder: (context, _) => AlertDialog(
          title: Text(l.canvasVersions),
          scrollable: true,
          content: SizedBox(
            width: 520,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!_readable || _canvas.versions.isEmpty) Text(l.canvasEmpty),
                for (final version
                    in _readable ? _canvas.versions : <CanvasVersionEntry>[])
                  ExpansionTile(
                    title: Text(
                      _revision(
                        version.version,
                        version.editor,
                        version.editedAt,
                      ),
                    ),
                    children: [
                      if (version.summary case final note?) Text(note),
                      CanvasMarkdown(version.text),
                      if (_canvas.view?.canEdit == true &&
                          !_canvas.view!.hasDraft)
                        TextButton(
                          onPressed: () => Navigator.pop(context, version),
                          child: Text(l.canvasRestore),
                        ),
                    ],
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(l.commonCancel),
            ),
          ],
        ),
      ),
    );
    if (!mounted || selected == null || !_readable) return;
    // Open the old text as an edit so restoring has the same conflict and
    // publish-note behavior as any other update.
    final current = _canvas.view;
    if (current != null && current.canEdit && !current.hasDraft) {
      await _edit(current, replacement: selected.text);
    }
  }
}

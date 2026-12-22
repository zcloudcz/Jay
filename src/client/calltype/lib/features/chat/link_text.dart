import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/l10n.dart';
import 'data_images.dart';
import 'links.dart';
import 'mentions.dart';

/// Opens a link; true when the platform accepted it.
typedef LinkLauncher = Future<bool> Function(Uri uri);

/// Default [LinkLauncher]: the system browser or mail app, on web a new tab
/// (spec 2026-11-10-clickable-links D8). Refuses every scheme except http,
/// https and mailto, also when a caller passes such a Uri by mistake.
Future<bool> launchExternalLink(Uri uri) async {
  if (!isOpenableLink(uri)) return false;
  return launchUrl(
    uri,
    mode: LaunchMode.externalApplication,
    webOnlyWindowName: '_blank',
  );
}

/// Test seam for widgets that do not take a launcher themselves (channel
/// posts): when set, every [LinkifiedText] without its own launcher uses it.
@visibleForTesting
LinkLauncher? debugLinkLauncherOverride;

/// Message text with tappable links (http/https/www/e-mail).
///
/// Tap opens the link. Long press (touch) or right click (mouse) on a link
/// opens a small sheet with "Open link" / "Copy link"; long press elsewhere
/// calls [onLongPressOutsideLink] (the message menu). Text without links or mentions
/// renders as a plain [Text], exactly as before.
class LinkifiedText extends StatefulWidget {
  const LinkifiedText(
    this.text, {
    super.key,
    this.mentions = const [],
    this.onMention,
    this.style,
    required this.linkColor,
    this.onLongPressOutsideLink,
    this.launcher,
    this.selectable = false,
    this.mouseSelection = false,
  });

  final List<MentionView> mentions;
  final ValueChanged<String>? onMention;
  final String text;
  final TextStyle? style;

  /// Color of link text and underline (D12).
  final Color linkColor;

  /// Long press outside a link. Null = nothing happens there.
  final VoidCallback? onLongPressOutsideLink;

  /// Overrides [launchExternalLink] (tests).
  final LinkLauncher? launcher;

  /// Renders a [SelectableText] (channel posts, D11): links open on tap,
  /// long press keeps selecting text, there is no link sheet.
  final bool selectable;

  /// Use a selection region around the rendered spans so links and mentions
  /// keep participating in hit testing on desktop.
  final bool mouseSelection;

  @override
  State<LinkifiedText> createState() => _LinkifiedTextState();
}

class _LinkifiedTextState extends State<LinkifiedText> {
  final _textKey = GlobalKey();
  final _selection = SelectionListenerNotifier();
  bool _ownsBrowserMenu = false;

  void _restoreBrowserMenu() {
    if (_ownsBrowserMenu) {
      _ownsBrowserMenu = false;
      BrowserContextMenu.enableContextMenu();
    }
  }

  List<TextLink> _detected = const [];
  List<TextLink> _links = const [];
  List<TapGestureRecognizer> _recognizers = const [];
  final _mentionTaps = <MentionView, TapGestureRecognizer>{};
  final _linkSelections = <TextSelection>[];

  @override
  void initState() {
    super.initState();
    _detect(textChanged: true);
  }

  @override
  void didUpdateWidget(LinkifiedText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text ||
        !listEquals(oldWidget.mentions, widget.mentions) ||
        oldWidget.mouseSelection != widget.mouseSelection ||
        oldWidget.selectable != widget.selectable) {
      _disposeRecognizers();
      _detect(textChanged: oldWidget.text != widget.text);
    }
  }

  @override
  void dispose() {
    _disposeRecognizers();
    _restoreBrowserMenu();
    _selection.dispose();
    super.dispose();
  }

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    for (final tap in _mentionTaps.values) {
      tap.dispose();
    }
    _mentionTaps.clear();
    _recognizers = const [];
  }

  /// Runs the detector once per text, not per frame (D6).
  void _detect({required bool textChanged}) {
    if (textChanged) _detected = _imageParts() == null ? detectLinks(widget.text) : const [];
    _links = widget.mentions.isEmpty
        ? _detected
        : _detected
              .where(
                (link) => !widget.mentions.any(
                  (m) => m.start < link.end && link.start < m.end,
                ),
              )
              .toList();
    for (final m in widget.mentions) {
      if (!m.isSelf) {
        _mentionTaps[m] = TapGestureRecognizer()
          ..onTap = () => widget.onMention?.call(m.id);
      }
    }
    _recognizers = [for (final link in _links) _recognizerFor(link)];
  }

  TapGestureRecognizer _recognizerFor(TextLink link) {
    final recognizer = TapGestureRecognizer()..onTap = () => _open(link);
    if (!widget.selectable && !widget.mouseSelection) {
      recognizer.onSecondaryTapUp = (_) => _showLinkSheet(link);
    }
    return recognizer;
  }

  LinkLauncher get _launcher =>
      widget.launcher ?? debugLinkLauncherOverride ?? launchExternalLink;

  Future<void> _open(TextLink link) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final failed = context.l10n.chatLinkOpenFailed;
    var ok = false;
    try {
      ok = await _launcher(link.uri);
    } catch (_) {
      ok = false;
    }
    if (!ok) messenger?.showSnackBar(SnackBar(content: Text(failed)));
  }

  void _copy(TextLink link) {
    // Started synchronously inside the tap handler: browsers only allow
    // clipboard writes within a user gesture.
    Clipboard.setData(ClipboardData(text: link.text));
    ScaffoldMessenger.maybeOf(
      context,
    )?.showSnackBar(SnackBar(content: Text(context.l10n.chatLinkCopied)));
  }

  void _showLinkSheet(TextLink link) {
    final l10n = context.l10n;
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // The full target, wrapped, never shortened (D9).
              Padding(
                key: const Key('link-sheet-url'),
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text(
                  link.text,
                  style: Theme.of(sheetContext).textTheme.bodySmall,
                ),
              ),
              ListTile(
                leading: const Icon(Icons.open_in_new_rounded),
                title: Text(l10n.chatLinkOpen),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  _open(link);
                },
              ),
              ListTile(
                leading: const Icon(Icons.copy_rounded),
                title: Text(l10n.chatLinkCopy),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  _copy(link);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The link under [global], by the glyph boxes of the laid-out paragraph.
  TextLink? _linkAt(Offset global) {
    final paragraph = _findParagraph(
      _textKey.currentContext?.findRenderObject(),
    );
    if (paragraph == null) return null;
    final local = paragraph.globalToLocal(global);
    for (var i = 0; i < _links.length; i++) {
      final boxes = paragraph.getBoxesForSelection(_linkSelections[i]);
      for (final box in boxes) {
        if (box.toRect().inflate(2).contains(local)) return _links[i];
      }
    }
    return null;
  }

  static RenderParagraph? _findParagraph(RenderObject? node) {
    if (node == null) return null;
    if (node is RenderParagraph) return node;
    RenderParagraph? found;
    node.visitChildren((child) => found ??= _findParagraph(child));
    return found;
  }

  TextSpan _span() {
    final text = widget.text;
    final linkStyle = TextStyle(
      color: widget.linkColor,
      decoration: TextDecoration.underline,
      decorationColor: widget.linkColor,
    );
    final children = <InlineSpan>[];
    final colors = Theme.of(context).colorScheme;
    var pos = 0;
    var delta = 0;
    _linkSelections.clear();
    final mentions = widget.mentions.iterator;
    var more = mentions.moveNext();
    for (var i = 0; i <= _links.length; i++) {
      final next = i < _links.length ? _links[i].start : text.length;
      while (more && mentions.current.start < next) {
        final m = mentions.current;
        if (pos < m.start) {
          children.add(TextSpan(text: text.substring(pos, m.start)));
        }
        final label = '@${m.label}';
        children.add(
          TextSpan(
            text: label,
            semanticsLabel: context.l10n.mentionChipSemantics(m.label),
            style: TextStyle(
              color: m.isSelf ? colors.onPrimary : colors.onPrimaryContainer,
              backgroundColor: m.isSelf
                  ? colors.primary
                  : colors.primaryContainer,
              fontWeight: m.isSelf ? FontWeight.bold : FontWeight.w600,
            ),
            recognizer: _mentionTaps[m],
          ),
        );
        // Link hit testing uses displayed offsets, which change with each nickname.
        delta += label.length - (m.end - m.start);
        pos = m.end;
        more = mentions.moveNext();
      }
      if (i == _links.length) break;
      final link = _links[i];
      _linkSelections.add(
        TextSelection(
          baseOffset: link.start + delta,
          extentOffset: link.end + delta,
        ),
      );
      if (link.start > pos) {
        children.add(TextSpan(text: text.substring(pos, link.start)));
      }
      children.add(
        TextSpan(
          text: link.text,
          style: linkStyle,
          recognizer: _recognizers[i],
          mouseCursor: SystemMouseCursors.click,
        ),
      );
      pos = link.end;
    }
    if (pos < text.length) children.add(TextSpan(text: text.substring(pos)));
    return TextSpan(children: children);
  }

  // Check glyph boxes, not the bounding rectangle of a multiline selection.
  // Secondary clicks elsewhere retain the link and message actions.
  void _secondaryTap(TapUpDetails details) {
    final range = _selection.selection.range;
    final paragraph = _findParagraph(
      _textKey.currentContext?.findRenderObject(),
    );
    final global = details.globalPosition;
    if (range != null && paragraph != null) {
      final selection = TextSelection(
        baseOffset: range.startOffset,
        extentOffset: range.endOffset,
      );
      final local = paragraph.globalToLocal(global);
      if (paragraph.getBoxesForSelection(selection).any(
        (box) => box.toRect().contains(local),
      )) {
        final plain = paragraph.text.toPlainText(includeSemanticsLabels: false);
        final selected = selection.textInside(plain);
        final overlay =
            Overlay.of(context).context.findRenderObject()! as RenderBox;
        showMenu<void>(
          context: context,
          position: RelativeRect.fromSize(
            overlay.globalToLocal(global) & Size.zero,
            overlay.size,
          ),
          items: [
            PopupMenuItem(
              onTap: () => Clipboard.setData(ClipboardData(text: selected)),
              child: Text(MaterialLocalizations.of(context).copyButtonLabel),
            ),
          ],
        );
        return;
      }
    }
    final link = _linkAt(global);
    if (link != null) {
      _showLinkSheet(link);
    } else {
      widget.onLongPressOutsideLink?.call();
    }
  }

  // Text split at inline data URL images (bot answers), null when none.
  String? _partsFor;
  List<DataTextPart>? _parts;

  List<DataTextPart>? _imageParts() {
    if (_partsFor != widget.text) {
      _partsFor = widget.text;
      _parts = splitDataImages(widget.text);
    }
    return _parts;
  }

  Widget _withImages(List<DataTextPart> parts) {
    final children = <Widget>[];
    for (final part in parts) {
      if (part.isImage) {
        children.add(DataImageView(part.image!, alt: part.alt));
        continue;
      }
      final text = part.text.trim();
      if (text.isEmpty) continue;
      final lead = part.text.indexOf(text);
      final from = part.offset + lead;
      final to = from + text.length;
      children.add(
        LinkifiedText(
          text,
          mentions: [
            for (final m in widget.mentions)
              if (m.start >= from && m.end <= to)
                MentionView(
                  start: m.start - from,
                  end: m.end - from,
                  id: m.id,
                  label: m.label,
                  isSelf: m.isSelf,
                  isBot: m.isBot,
                ),
          ],
          onMention: widget.onMention,
          style: widget.style,
          linkColor: widget.linkColor,
          onLongPressOutsideLink: widget.onLongPressOutsideLink,
          launcher: widget.launcher,
          selectable: widget.selectable,
          mouseSelection: widget.mouseSelection,
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }

  @override
  Widget build(BuildContext context) {
    final parts = _imageParts();
    if (parts != null) return _withImages(parts);
    if (widget.mouseSelection) {
      final area = SelectionArea(
        child: SelectionListener(
          selectionNotifier: _selection,
          child: GestureDetector(
            onSecondaryTapUp: _secondaryTap,
            child: _links.isEmpty && widget.mentions.isEmpty
                ? Text(widget.text, key: _textKey, style: widget.style)
                : Text.rich(_span(), key: _textKey, style: widget.style),
          ),
        ),
      );
      if (!kIsWeb) return area;
      return MouseRegion(
        onEnter: (_) {
          _ownsBrowserMenu = true;
          BrowserContextMenu.disableContextMenu();
        },
        onExit: (_) => _restoreBrowserMenu(),
        child: area,
      );
    }
    if (_links.isEmpty && widget.mentions.isEmpty) {
      return widget.selectable
          ? SelectableText(widget.text, style: widget.style)
          : Text(widget.text, style: widget.style);
    }
    if (widget.selectable) {
      return SelectableText.rich(_span(), style: widget.style);
    }
    return GestureDetector(
      // Wins the long press over the bubble's own detector, so it has to
      // forward a long press outside a link to the message menu itself.
      onLongPressStart: (details) {
        final link = _linkAt(details.globalPosition);
        if (link != null) {
          _showLinkSheet(link);
        } else {
          widget.onLongPressOutsideLink?.call();
        }
      },
      child: Text.rich(_span(), key: _textKey, style: widget.style),
    );
  }
}

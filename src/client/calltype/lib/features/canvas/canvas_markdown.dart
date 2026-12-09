import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../l10n/l10n.dart';

/// Render Markdown as Flutter text only. Image destinations and HTML never
/// become widgets or enter a browser renderer.
class CanvasMarkdown extends StatelessWidget {
  const CanvasMarkdown(this.text, {super.key});

  final String text;

  static final _block = RegExp(r'^(#{1,6})\s+|^([-*+]|\d+\.)\s+|^>\s?');
  static final _inline = RegExp(
    r'(!?)\[([^\]\n]*)\]\(([^\s)]+)\)|\*\*(.+?)\*\*|\*(.+?)\*|`([^`]+)`',
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    var code = false;
    final lines = <Widget>[];
    for (final line in text.split('\n')) {
      if (line.startsWith('```')) {
        code = !code;
        lines.add(const SizedBox(height: 4));
      } else {
        lines.add(_line(context, line, theme, code));
      }
    }
    return SelectionArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: lines,
      ),
    );
  }

  Widget _line(BuildContext context, String line, ThemeData theme, bool code) {
    if (code) {
      return Text(line, style: const TextStyle(fontFamily: 'monospace'));
    }
    final block = _block.firstMatch(line);
    final heading = block?.group(1);
    final marker = block?.group(2);
    final content = line.substring(block?.end ?? 0);
    final spans = <InlineSpan>[
      if (marker != null)
        TextSpan(text: marker.endsWith('.') ? '$marker ' : '• '),
    ];
    var offset = 0;
    for (final token in _inline.allMatches(content)) {
      spans.add(TextSpan(text: content.substring(offset, token.start)));
      final label = token.group(2);
      final uri = Uri.tryParse(token.group(3) ?? '');
      if (label != null) {
        if (token.group(1)!.isEmpty &&
            uri != null &&
            (uri.scheme == 'https' || uri.scheme == 'http') &&
            uri.host.isNotEmpty) {
          spans.add(
            WidgetSpan(
              child: TextButton(
                onPressed: () async {
                  try {
                    if (await launchUrl(
                      uri,
                      mode: LaunchMode.externalApplication,
                    )) {
                      return;
                    }
                  } catch (_) {
                    // The platform may reject an external launch.
                  }
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(context.l10n.chatLinkOpenFailed)),
                    );
                  }
                },
                child: Text(label.isEmpty ? uri.host : label),
              ),
            ),
          );
        } else {
          spans.add(TextSpan(text: label));
        }
      } else {
        spans.add(
          TextSpan(
            text: token.group(4) ?? token.group(5) ?? token.group(6),
            style: TextStyle(
              fontWeight: token.group(4) == null ? null : FontWeight.bold,
              fontStyle: token.group(5) == null ? null : FontStyle.italic,
              fontFamily: token.group(6) == null ? null : 'monospace',
            ),
          ),
        );
      }
      offset = token.end;
    }
    spans.add(TextSpan(text: content.substring(offset)));
    return Text.rich(
      TextSpan(
        style: heading == null
            ? null
            : heading.length == 1
            ? theme.textTheme.headlineSmall
            : theme.textTheme.titleMedium,
        children: spans,
      ),
    );
  }
}

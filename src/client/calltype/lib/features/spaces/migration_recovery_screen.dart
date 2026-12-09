import 'dart:convert';

import 'package:calltype_core/storage/migration_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';

class MigrationRecoveryScreen extends StatefulWidget {
  const MigrationRecoveryScreen({
    super.key,
    required this.failure,
    required this.retry,
  });

  final MigrationFailure failure;
  final Future<void> Function() retry;

  @override
  State<MigrationRecoveryScreen> createState() =>
      _MigrationRecoveryScreenState();
}

class _MigrationRecoveryScreenState extends State<MigrationRecoveryScreen> {
  bool _retrying = false;

  Future<void> _export() async {
    // The diagnostic deliberately excludes the underlying error and stack.
    await Clipboard.setData(
      ClipboardData(text: jsonEncode(widget.failure.toDiagnosticJson())),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(context.l10n.spaceDiagnosticCopied)));
  }

  Future<void> _retry() async {
    setState(() => _retrying = true);
    try {
      await widget.retry();
    } finally {
      if (mounted) setState(() => _retrying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l.spaceRecoveryTitle)),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.storage_outlined, size: 40),
                const SizedBox(height: 16),
                Text(l.spaceRecoveryBody),
                const SizedBox(height: 16),
                if (_retrying) const LinearProgressIndicator(),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    FilledButton(
                      onPressed: _retrying ? null : _retry,
                      child: Text(l.commonRetry),
                    ),
                    OutlinedButton(
                      onPressed: _export,
                      child: Text(l.spaceExportDiagnostic),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

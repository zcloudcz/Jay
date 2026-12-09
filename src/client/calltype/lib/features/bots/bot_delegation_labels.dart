import 'package:calltype_core/crypto/bot_delegation.dart';
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import 'bot_delegation_service.dart';

String delegationTime(BuildContext context, int milliseconds) {
  final material = MaterialLocalizations.of(context);
  // The wire accepts JSON-safe integers, slightly beyond Dart's date range.
  final time = DateTime.fromMillisecondsSinceEpoch(
    milliseconds.clamp(-8640000000000000, 8640000000000000),
  );
  return '${material.formatShortDate(time)} '
      '${material.formatTimeOfDay(TimeOfDay.fromDateTime(time), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context))}';
}

String granteeKindLabel(AppLocalizations l10n, GranteeKind kind) =>
    switch (kind) {
      GranteeKind.identity => l10n.contactsTitle,
      GranteeKind.space => l10n.spacePlaceholder,
      GranteeKind.group => l10n.delegationGroup,
    };

String scopeLabel(AppLocalizations l10n, BotScope scope) => switch (scope) {
  BotScope.chat => l10n.delegationChat,
  BotScope.steer => l10n.delegationSteer,
  BotScope.model => l10n.delegationModels,
  BotScope.actions => l10n.delegationActions,
  BotScope.approve => l10n.delegationApprove,
  BotScope.agent => l10n.delegationAgent,
  BotScope.secrets => l10n.delegationSecrets,
};

String progressLabel(AppLocalizations l10n, BotDelegationProgress progress) =>
    switch (progress) {
      BotDelegationProgress.pending => l10n.delegationPending,
      BotDelegationProgress.partial => l10n.delegationPartial,
      BotDelegationProgress.applied => l10n.delegationApplied,
      BotDelegationProgress.appliedDeliveryPending =>
        l10n.delegationDeliveryPending,
      BotDelegationProgress.rejected => l10n.delegationRejected,
    };

/// Maps authenticated wire codes to user-facing text. Unknown values stay
/// generic so diagnostics can never expose raw host details in this view.
class DelegationRejection extends StatelessWidget {
  const DelegationRejection({
    super.key,
    this.reason,
    this.detail,
    this.botTime,
  });

  final String? reason;
  final String? detail;
  final int? botTime;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(switch (reason) {
          'bad_signature' => l10n.delegationBadSignature,
          'wrong_bot' => l10n.delegationWrongBot,
          'wrong_owner' => l10n.delegationWrongOwner,
          'not_canonical' => l10n.delegationCanonical,
          'stale_version' => l10n.delegationStale,
          'clock_skew' => l10n.delegationClock,
          _ => l10n.delegationInvalidGrant,
        }),
        if (reason == 'clock_skew' && botTime != null)
          Text(l10n.delegationBotTime(delegationTime(context, botTime!))),
        if (reason == 'invalid_grant' && detail != null)
          Text(switch (detail) {
            'limit' => l10n.delegationLimit,
            'root_unverified' => l10n.delegationRootUnverified,
            'not_a_member' => l10n.delegationMembership,
            'bad_in' => l10n.delegationBadLocation,
            'unisolated' => l10n.delegationIsolationLimits,
            _ => l10n.spaceInvalidInput,
          }),
      ],
    );
  }
}

class BotIsolationReport extends StatelessWidget {
  const BotIsolationReport({super.key, this.status});

  final BotIsolationStatus? status;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final report = status;
    final backend = report?.backend;
    const knownBackends = {
      'bwrap',
      'sandbox-exec',
      'sudo',
      'windows-user',
      'none',
      'bridge-user',
      'remote',
    };
    return Card(
      child: ListTile(
        leading: Icon(
          report?.mode == BotIsolationMode.unisolated
              ? Icons.warning_amber_outlined
              : Icons.shield_outlined,
        ),
        title: Text(switch (report?.mode) {
          BotIsolationMode.verified => l10n.delegationIsolated,
          BotIsolationMode.unisolated => l10n.delegationUnisolated,
          BotIsolationMode.notApplicable => l10n.delegationNoProcess,
          null => l10n.delegationNoIsolationReport,
        }),
        subtitle: report == null
            ? null
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(l10n.delegationLastReported),
                  if (knownBackends.contains(backend)) Text(backend!),
                  if (report.checkedAt case final checkedAt?)
                    Text(delegationTime(context, checkedAt)),
                  if (report.mode == BotIsolationMode.unisolated)
                    Text(l10n.delegationIsolationLimits),
                ],
              ),
      ),
    );
  }
}

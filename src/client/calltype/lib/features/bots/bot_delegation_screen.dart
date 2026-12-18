import 'dart:async';

import 'package:calltype_core/crypto/bot_delegation.dart';
import 'package:calltype_core/devices/identity_key_sync.dart'
    show identityKeyCopyEnabled;
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import 'bot_delegation_labels.dart';
import 'bot_delegation_service.dart';
import 'bot_grant_editor.dart';

class BotDelegationScreen extends StatefulWidget {
  const BotDelegationScreen({
    super.key,
    required this.service,
    required this.initial,
    required this.botName,
    required this.loadTargets,
    required this.loadModels,
  });

  final BotDelegationService service;
  final BotDelegationSnapshot initial;
  final String botName;
  final Future<List<BotGrantTarget>> Function() loadTargets;
  final Future<List<BotRunModel>> Function() loadModels;

  @override
  State<BotDelegationScreen> createState() => _BotDelegationScreenState();
}

class _BotDelegationScreenState extends State<BotDelegationScreen>
    with WidgetsBindingObserver {
  late BotDelegationSnapshot _state = widget.initial;
  late final StreamSubscription<String> _changes;
  BotDelegationProposal? _proposal;
  List<BotGrantTarget> _targets = const [];
  List<BotRunModel> _models = const [];
  bool _busy = false;
  bool _refreshing = false;
  int _readGeneration = 0;
  int _listRevision = 0;
  MaterialPageRoute<BotGrant>? _editor;
  List<BotGrant>? _draft;
  BotDelegationPolicy? _draftPolicy;

  BotDelegationService get _service => widget.service;
  String get _id => widget.initial.botId;
  bool get _owner => _state.answered && _state.isMine && !_state.keyMismatch;
  bool get _canSign => _owner && _state.canSign;
  bool get _inProgress => switch (_state.status) {
    BotDelegationProgress.pending || BotDelegationProgress.partial => true,
    _ => false,
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _changes = _service.changes.where((bot) => bot == _id).listen((_) {
      unawaited(_read());
    });
    unawaited(_loadChoices());
    unawaited(_read());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(_read());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_changes.cancel());
    super.dispose();
  }

  Future<void> _read() async {
    final generation = ++_readGeneration;
    try {
      final state = await _service.snapshot(_id);
      if (mounted && generation == _readGeneration) {
        final revision = _listRevision;
        setState(() {
          // Two linked devices can sign different lists at the same version.
          if (_state.baseHash != state.baseHash ||
              !listEquals(
                _state.trackedList?.canonicalBytes(),
                state.trackedList?.canonicalBytes(),
              )) {
            _listRevision++;
            _proposal = null;
            _draft = null;
            _draftPolicy = null;
          }
          _state = state;
        });
        // Grants have no stable IDs. Return to the updated list instead of
        // applying an open form to whoever now occupies the same index.
        final editor = _editor;
        if (revision != _listRevision && editor != null && editor.isActive) {
          editor.navigator!.removeRoute(editor);
          if (!state.draftSuperseded) {
            _notice(Text(context.l10n.delegationStale));
          }
        }
      }
    } catch (_) {
      // The last authenticated report remains visible.
    }
  }

  Future<void> _refresh() async {
    setState(() => _refreshing = true);
    try {
      await _service.load(_id);
      await _read();
      await _loadChoices();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _loadChoices() async {
    await Future.wait([
      () async {
        try {
          final targets = await widget.loadTargets();
          if (mounted) setState(() => _targets = targets);
        } catch (_) {
          // Existing grant IDs remain available even without local names.
        }
      }(),
      () async {
        try {
          final models = await widget.loadModels();
          if (mounted) setState(() => _models = models);
        } catch (_) {
          // Advertised models may be temporarily unavailable.
        }
      }(),
    ]);
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy || !_canSign) return;
    setState(() => _busy = true);
    try {
      await action();
    } on BotDelegationRefused catch (error) {
      if (!mounted) return;
      final l10n = context.l10n;
      _notice(switch (error.reason) {
        BotDelegationRefusal.notPrimary => Text(
          // "Not received yet" is true only while the key is copied to
          // linked devices (C2, off in 1.5.0).
          identityKeyCopyEnabled && _state.isMine && !_state.isPrimary
              ? l10n.delegationKeyNotHere
              : l10n.delegationUnavailable,
        ),
        BotDelegationRefusal.notRootOwner => Text(l10n.delegationUnavailable),
        BotDelegationRefusal.staleBase => Text(l10n.delegationStale),
        // TODO(ui, Codex): own text (jay-160-pipeline/ui-todo.md item 2).
        BotDelegationRefusal.cannotVerify => Text(l10n.delegationUnavailable),
        BotDelegationRefusal.invalidList => DelegationRejection(
          reason: error.detail == 'not_canonical'
              ? error.detail
              : 'invalid_grant',
          detail: error.detail,
        ),
      });
    } catch (_) {
      if (mounted) _notice(Text(context.l10n.delegationFailed));
    } finally {
      await _read();
      if (mounted) setState(() => _busy = false);
    }
  }

  void _notice(Widget message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: message));
  }

  Future<void> _reviewFirstList() => _run(() async {
    final revision = _listRevision;
    final proposal = await _service.proposeFirstList(_id);
    if (revision != _listRevision) return;
    if (!mounted) return;
    if (proposal == null) {
      _notice(Text(context.l10n.delegationUnavailable));
      return;
    }
    setState(() => _proposal = proposal);
  });

  Future<void> _publish(BotDelegationPolicy policy, List<BotGrant> grants) {
    if (_busy || !_canSign) return Future.value();
    return _run(() async {
      setState(() {
        _draft = grants;
        _draftPolicy = policy;
      });
      await _service.publish(
        _id,
        policy: policy,
        grants: grants,
        // The list was prepared from the snapshot on screen; the service
        // refuses it when another device changed the list meanwhile.
        expectedBase: _state.baseHash,
      );
      if (!mounted) return;
      setState(() {
        _proposal = null;
        _draft = null;
        _draftPolicy = null;
      });
    });
  }

  String _targetName(GranteeKind kind, String id) {
    for (final target in _targets) {
      if (target.kind == kind && target.id == id) return target.name;
    }
    return id;
  }

  Set<BotScope> get _allowedScopes => {
    for (final scope in BotScope.values)
      if ((_state.root?.verified == true ||
              !BotScope.privileged.contains(scope)) &&
          (_state.isolation?.mode != BotIsolationMode.unisolated ||
              (scope != BotScope.agent && scope != BotScope.secrets)))
        scope,
  };

  Future<void> _edit(
    BotDelegationPolicy policy,
    List<BotGrant> grants,
    int? index,
  ) async {
    final revision = _listRevision;
    final editor = MaterialPageRoute<BotGrant>(
      builder: (_) => BotGrantEditor(
        targets: _targets.where((target) => target.id != _id).toList(),
        models: _models,
        allowedScopes: _allowedScopes,
        grant: index == null ? null : grants[index],
      ),
    );
    _editor = editor;
    final result = await Navigator.of(context).push(editor);
    if (_editor == editor) _editor = null;
    if (!mounted || result == null || !_canSign) return;
    if (revision != _listRevision) {
      _notice(Text(context.l10n.delegationStale));
      return;
    }
    final edited = [...grants];
    if (index == null) {
      edited.add(result);
    } else {
      edited[index] = result;
    }
    if (_proposal != null) {
      setState(() => _draft = edited);
    } else {
      await _publish(policy, edited);
    }
  }

  Future<void> _revoke(
    BotDelegationPolicy policy,
    List<BotGrant> grants,
    int? index,
  ) async {
    final revision = _listRevision;
    final remaining = index == null
        ? <BotGrant>[]
        : ([...grants]..removeAt(index));
    if (_proposal != null) {
      // Removing an unsigned proposal row only changes the draft.
      setState(() => _draft = remaining);
      return;
    }
    final l10n = context.l10n;
    final action = index == null
        ? l10n.delegationRevokeAll
        : l10n.delegationRevoke;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(action),
        content: Text(l10n.delegationRevokeHelp),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || !_canSign) return;
    if (revision != _listRevision) {
      _notice(Text(context.l10n.delegationStale));
      return;
    }
    await _publish(policy, remaining);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final inForce = _state.inForce;
    final latest = _state.trackedList;
    final proposal = _proposal;
    final policy = _canSign
        ? _draftPolicy ?? proposal?.policy ?? latest?.policy
        : inForce?.policy;
    final grants =
        _draft ?? proposal?.grants ?? latest?.grants ?? const <BotGrant>[];
    final canEdit = _canSign && !_busy && !_refreshing;
    // A snapshot can change after build but before the next frame. Never
    // pair grants captured by old controls with the new snapshot's hash.
    final revision = _listRevision;
    bool currentList() {
      if (revision == _listRevision) return true;
      _notice(Text(context.l10n.delegationStale));
      return false;
    }

    VoidCallback? listAction(VoidCallback action) => canEdit
        ? () {
            if (currentList()) action();
          }
        : null;

    final showingDraft =
        _draft != null || _state.status == BotDelegationProgress.rejected;
    final editApplied =
        _canSign && !_inProgress && !showingDraft && proposal == null;
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.delegationTitle),
        actions: [
          if (_owner)
            IconButton(
              tooltip: l10n.commonRetry,
              onPressed: _refreshing || _busy
                  ? null
                  : () async {
                      try {
                        await _refresh();
                      } catch (_) {
                        if (mounted) _notice(Text(l10n.delegationFailed));
                      }
                    },
              icon: const Icon(Icons.refresh),
            ),
        ],
      ),
      body: !_owner
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  _state.keyMismatch
                      ? l10n.delegationKeyMismatch
                      : l10n.delegationUnavailable,
                ),
              ),
            )
          : Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Text(
                      widget.botName,
                      style: Theme.of(context).textTheme.headlineSmall,
                    ),
                    if (_busy || _refreshing) const LinearProgressIndicator(),
                    if (_state.draftSuperseded)
                      Semantics(
                        liveRegion: true,
                        child: Text(l10n.delegationDraftSuperseded),
                      ),
                    // C2 off (1.5.0): a linked device shows the list read
                    // only; no key is on its way, so no "not yet" notice.
                    if (identityKeyCopyEnabled && !_state.isPrimary)
                      Text(l10n.delegationKeyNotHere),
                    if (_state.root case final root?) ...[
                      Text(
                        l10n.delegationRoot(
                          _targetName(GranteeKind.identity, root.ownerId),
                        ),
                      ),
                      Text(l10n.delegationPinned(root.keyFp)),
                      Text(
                        root.verified
                            ? l10n.delegationVerified
                            : l10n.delegationRootUnverified,
                      ),
                    ],
                    if (_state.ownFingerprint case final fingerprint?)
                      Text(l10n.delegationOwnKey(fingerprint)),
                    BotIsolationReport(status: _state.isolation),
                    if (_state.legacy case final legacy?)
                      _operatorSettings(legacy),
                    if (_state.status != null) _progress(),
                    _heading(context, l10n.delegationGrants),
                    if (inForce != null) ...[
                      Text(l10n.delegationVersion(inForce.version)),
                      if (_state.appliedAt case final appliedAt?)
                        Text(
                          l10n.delegationAppliedAt(
                            delegationTime(context, appliedAt),
                          ),
                        ),
                    ],
                    if (inForce == null || inForce.grants.isEmpty)
                      Text(l10n.delegationEmpty),
                    if (!editApplied)
                      for (final grant in inForce?.grants ?? const <BotGrant>[])
                        _grantTile(grant),
                    if (_inProgress && latest != null && !_canSign) ...[
                      _heading(context, l10n.delegationDraft),
                      for (final grant in latest.grants) _grantTile(grant),
                    ],
                    if (canEdit && policy == null && !_inProgress)
                      FilledButton(
                        onPressed: _reviewFirstList,
                        child: Text(l10n.delegationReview),
                      ),
                    if (policy != null) ...[
                      if (proposal != null)
                        _heading(context, l10n.delegationReview)
                      else if ((showingDraft || _inProgress) && _canSign)
                        _heading(context, l10n.delegationDraft),
                      if (proposal != null &&
                          proposal.unresolvedHandles.isNotEmpty)
                        Text(
                          l10n.delegationUnresolved(
                            proposal.unresolvedHandles.join(', '),
                          ),
                        ),
                      if (_canSign)
                        for (final (index, grant) in grants.indexed)
                          _grantTile(
                            grant,
                            edit: listAction(
                              () => _edit(policy, grants, index),
                            ),
                            revoke: listAction(
                              () => _revoke(policy, grants, index),
                            ),
                          ),
                      _policySwitches(
                        policy,
                        canEdit
                            ? (newPolicy) {
                                if (!currentList()) return;
                                if (proposal != null) {
                                  setState(() => _draftPolicy = newPolicy);
                                } else {
                                  unawaited(_publish(newPolicy, grants));
                                }
                              }
                            : null,
                      ),
                      if (_canSign)
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            OutlinedButton.icon(
                              onPressed: grants.length < maxBotGrants
                                  ? listAction(
                                      () => _edit(policy, grants, null),
                                    )
                                  : null,
                              icon: const Icon(Icons.add),
                              label: Text(l10n.delegationAdd),
                            ),
                            TextButton(
                              onPressed: grants.isNotEmpty
                                  ? listAction(
                                      () => _revoke(policy, grants, null),
                                    )
                                  : null,
                              child: Text(l10n.delegationRevokeAll),
                            ),
                            if (proposal != null || showingDraft)
                              FilledButton(
                                onPressed: listAction(
                                  () => _publish(policy, grants),
                                ),
                                child: Text(l10n.delegationSign),
                              ),
                          ],
                        ),
                    ],
                  ],
                ),
              ),
            ),
    );
  }

  Widget _operatorSettings(BotLegacyConfig config) {
    final l10n = context.l10n;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: Text(l10n.delegationOperator),
      subtitle: Text(
        _state.mode == BotDelegationMode.signed
            ? l10n.delegationSignedMode
            : l10n.delegationLegacyMode,
      ),
      children: [
        if (config.staticHandles.isNotEmpty)
          ListTile(title: Text(config.staticHandles.join(', '))),
        SwitchListTile(
          title: Text(l10n.delegationGroupPolicy),
          value: config.groupMembers,
          onChanged: null,
        ),
        SwitchListTile(
          title: Text(l10n.delegationDmPolicy),
          value: config.publicDm,
          onChanged: null,
        ),
      ],
    );
  }

  Widget _policySwitches(
    BotDelegationPolicy policy,
    ValueChanged<BotDelegationPolicy>? change,
  ) {
    final l10n = context.l10n;
    final legacy = _state.legacy;
    final group = legacy?.groupMembers == true;
    final dm = legacy?.publicDm == true;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _heading(context, l10n.delegationPolicy),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(l10n.delegationGroupPolicy),
          value: group && policy.groupMembers,
          onChanged: group && change != null
              ? (value) => change(
                  BotDelegationPolicy(
                    groupMembers: value,
                    publicDm: dm && policy.publicDm,
                  ),
                )
              : null,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(l10n.delegationDmPolicy),
          subtitle: Text(l10n.delegationDmHelp),
          value: dm && policy.publicDm,
          onChanged: dm && change != null
              ? (value) => change(
                  BotDelegationPolicy(
                    groupMembers: group && policy.groupMembers,
                    publicDm: value,
                  ),
                )
              : null,
        ),
      ],
    );
  }

  Widget _progress() {
    final l10n = context.l10n;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _heading(context, progressLabel(l10n, _state.status!)),
            if (_state.trackedList case final list?)
              Text(l10n.delegationVersion(list.version)),
            Text(
              l10n.delegationDeviceCount(
                _state.devicesApplied,
                _state.devicesTotal,
              ),
            ),
            for (final entry in _state.deviceProgress.entries)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(progressLabel(l10n, entry.value)),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(entry.key),
                    if (entry.value == BotDelegationProgress.rejected)
                      DelegationRejection(
                        reason: _state.acks[entry.key]?.reason,
                        detail: _state.acks[entry.key]?.detail,
                        botTime: _state.acks[entry.key]?.botTime,
                      ),
                    if (_state.acks[entry.key]?.relayError case final error?
                        when entry.value ==
                            BotDelegationProgress.appliedDeliveryPending)
                      Text(switch (error) {
                        'not_a_member' => l10n.delegationMembership,
                        'invalid_bot_policy' => l10n.delegationLimit,
                        _ => l10n.delegationFailed,
                      }),
                  ],
                ),
              ),
            if (_state.status == BotDelegationProgress.rejected &&
                !_state.deviceProgress.containsValue(
                  BotDelegationProgress.rejected,
                ))
              DelegationRejection(reason: _state.reason, detail: _state.detail),
            if (_canSign &&
                _state.sent != null &&
                _state.reported == null &&
                _state.status != BotDelegationProgress.applied)
              TextButton(
                onPressed: _busy
                    ? null
                    : () => _run(() => _service.resend(_id)),
                child: Text(l10n.delegationResend),
              ),
          ],
        ),
      ),
    );
  }

  Widget _grantTile(
    BotGrant grant, {
    VoidCallback? edit,
    VoidCallback? revoke,
  }) {
    final l10n = context.l10n;
    final target = _targetName(grant.kind, grant.granteeId);
    final expiry = grant.expiresAt;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(target == grant.granteeId ? grant.label ?? target : target),
            if (grant.label case final label? when target != grant.granteeId)
              Text(label),
            Text(granteeKindLabel(l10n, grant.kind)),
            Text(
              grant.scopes.map((scope) => scopeLabel(l10n, scope)).join(', '),
            ),
            if (grant.models case final modelIds?)
              Text(
                l10n.delegationRestrictedModels(
                  [
                    for (final id in modelIds)
                      _models
                              .where((option) => option.id == id)
                              .firstOrNull
                              ?.label ??
                          id,
                  ].join(', '),
                ),
              ),
            if (grant.inConversations case final locations?)
              Text(
                l10n.delegationRestrictedLocations(
                  locations
                      .map((id) => _targetName(GranteeKind.group, id))
                      .join(', '),
                ),
              ),
            if (grant.direct) Text(l10n.delegationDirect),
            Text(
              expiry == null
                  ? l10n.spaceNoExpiry
                  : l10n.delegationExpiresAt(delegationTime(context, expiry)),
            ),
            if (expiry != null &&
                expiry <= DateTime.now().millisecondsSinceEpoch)
              Text(l10n.delegationExpired),
            if (edit != null || revoke != null)
              Wrap(
                spacing: 8,
                children: [
                  if (edit != null)
                    TextButton(
                      onPressed: edit,
                      child: Text(l10n.chatMessageEdit),
                    ),
                  if (revoke != null)
                    TextButton(
                      onPressed: revoke,
                      child: Text(l10n.delegationRevoke),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

Widget _heading(BuildContext context, String text) => Padding(
  padding: const EdgeInsets.only(top: 12, bottom: 4),
  child: Text(text, style: Theme.of(context).textTheme.titleMedium),
);

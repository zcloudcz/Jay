import 'dart:async';
import 'dart:typed_data';

import 'package:calltype_core/devices/identity_key_sync.dart'
    show identityKeyCopyEnabled;
import 'package:calltype/features/bots/bot_delegation_directory.dart';
import 'package:calltype/features/bots/bot_delegation_labels.dart';
import 'package:calltype/features/bots/bot_delegation_screen.dart';
import 'package:calltype/features/bots/bot_delegation_service.dart';
import 'package:calltype/features/bots/bot_grant_editor.dart';
import 'package:calltype/l10n/app_localizations.dart';
import 'package:calltype_core/crypto/bot_delegation.dart';
import 'package:calltype_core/messaging/bot_delegation.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

const _bot = '77f00000-0000-4000-8000-0000000000b0';
const _owner = '8a1d0000-0000-4000-8000-000000000001';
const _member = 'c3d40000-0000-4000-8000-000000000002';
const _fingerprint = '0000 1111 2222 3333 4444 5555 6666 7777';
const _policy = BotDelegationPolicy(groupMembers: false, publicDm: false);
final _grant = BotGrant(
  kind: GranteeKind.identity,
  granteeId: _member,
  scopes: {BotScope.chat},
);

BotDelegationList _list(int version, List<BotGrant> grants) =>
    BotDelegationList(
      botId: _bot,
      ownerId: _owner,
      version: version,
      issuedAt: 1765270800000,
      policy: _policy,
      grants: grants,
    );

BotDelegationSnapshot _state({
  String baseHash = '',
  bool mine = true,
  bool answered = true,
  bool mismatch = false,
  bool hasKey = true,
  bool superseded = false,
  BotDelegationList? applied,
  BotDelegationList? sent,
  BotDelegationProgress? progress,
  BotIsolationStatus? isolation,
}) => BotDelegationSnapshot(
  botId: _bot,
  baseHash: baseHash,
  answered: answered,
  isMine: mine,
  keyMismatch: mismatch,
  canSign: hasKey && mine && !mismatch,
  isPrimary: hasKey,
  devicesTotal: 2,
  devicesApplied: progress == BotDelegationProgress.partial ? 1 : 0,
  acks: const {
    _bot: BotDelegationDeviceAck(
      status: BotDelegationStatus.rejected,
      version: 1,
      at: 1765270800000,
      reason: 'clock_skew',
      botTime: 1765270800000,
    ),
  },
  deviceProgress: progress == null ? const {} : {_bot: progress},
  root: const BotRootOwner(
    ownerId: _owner,
    keyFp: _fingerprint,
    verified: true,
  ),
  ownFingerprint: _fingerprint,
  legacy: const BotLegacyConfig(
    staticHandles: ['CT-JANA-XXXX'],
    groupMembers: true,
    publicDm: false,
  ),
  mode: applied == null ? BotDelegationMode.legacy : BotDelegationMode.signed,
  inForce: applied,
  reported: superseded ? applied : null,
  draftSuperseded: superseded,
  sent: sent,
  status: progress,
  isolation: isolation,
);

class _Service extends Fake implements BotDelegationService {
  _Service(this.current);

  BotDelegationSnapshot current;
  final updates = StreamController<String>.broadcast();
  final submissions = <List<BotGrant>>[];
  int resends = 0;
  BotDelegationRefusal? refusal;

  @override
  Stream<String> get changes => updates.stream;

  @override
  Future<BotDelegationSnapshot> snapshot(String botId) async => current;

  @override
  Future<BotDelegationSnapshot> load(String botId) async => current;

  @override
  Future<BotDelegationProposal> proposeFirstList(String botId) async =>
      BotDelegationProposal(
        policy: _policy,
        grants: [_grant],
        unresolvedHandles: const ['CT-GONE-XXXX'],
      );

  @override
  Future<BotDelegationSnapshot> publish(
    String botId, {
    required BotDelegationPolicy policy,
    required List<BotGrant> grants,
    String? expectedBase,
  }) async {
    if (refusal case final reason?) throw BotDelegationRefused(reason);
    submissions.add(grants);
    current = _state(
      applied: current.inForce,
      sent: _list(
        (current.sent?.version ?? current.inForce?.version ?? 0) + 1,
        grants,
      ),
      progress: BotDelegationProgress.pending,
    );
    updates.add(botId);
    return current;
  }

  @override
  Future<void> resend(String botId) async {
    resends++;
  }

  @override
  Future<void> close() => updates.close();
}

const _targets = [
  BotGrantTarget(GranteeKind.identity, _member, 'Jana'),
  BotGrantTarget(GranteeKind.space, 'space', 'Studio'),
  BotGrantTarget(GranteeKind.group, 'group', 'Private room', spaceId: 'space'),
];

Widget _app(Widget home, [String locale = 'en']) => MaterialApp(
  locale: Locale(locale),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: home,
);

Future<void> _open(
  WidgetTester tester,
  _Service service, {
  String locale = 'en',
}) async {
  addTearDown(service.close);
  await tester.binding.setSurfaceSize(const Size(900, 1600));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    _app(
      BotDelegationScreen(
        service: service,
        initial: service.current,
        botName: 'Studio bot',
        loadTargets: () async => _targets,
        loadModels: () async => const [
          BotRunModel(id: 'studio', label: 'Studio model'),
        ],
      ),
      locale,
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final locale in ['en', 'cs']) {
    testWidgets(
      'explains when Jay cannot verify the device link before signing in $locale',
      (tester) async {
        final service = _Service(_state(hasKey: false))
          ..refusal = BotDelegationRefusal.cannotVerify;
        await _open(tester, service, locale: locale);
        final strings = AppLocalizations.of(
          tester.element(find.byType(BotDelegationScreen)),
        );
        expect(find.text(strings.delegationKeyNotHere), findsOneWidget);
        expect(find.text(strings.delegationReview), findsNothing);

        // Key delivery updates the open screen without a lifecycle change.
        service.current = _state();
        service.updates.add(_bot);
        await tester.pumpAndSettle();
        expect(find.text(strings.delegationKeyNotHere), findsNothing);
        await tester.tap(find.text(strings.delegationReview));
        await tester.pumpAndSettle();
        await tester.tap(find.text(strings.delegationSign));
        await tester.pumpAndSettle();
        expect(
          find.textContaining(
            locale == 'cs'
                ? 'ověřit, že je toto zařízení stále propojené'
                : 'verify that this device is still linked',
          ),
          findsOneWidget,
        );
        expect(find.text(strings.delegationKeyNotHere), findsNothing);
        expect(find.text(strings.delegationUnavailable), findsNothing);
        expect(service.submissions, isEmpty);
      },
    );
  }

  testWidgets('a policy tap before repaint cannot restore revoked grants', (
    tester,
  ) async {
    final service = _Service(
      _state(baseHash: 'original', applied: _list(1, [_grant])),
    );
    await _open(tester, service);
    final toggle = tester
        .widgetList<SwitchListTile>(find.byType(SwitchListTile))
        .firstWhere((tile) => tile.onChanged != null);
    service.current = _state(baseHash: 'replacement', applied: _list(2, []));
    service.updates.add(_bot);
    // Deliver the snapshot without drawing the replacement controls yet.
    await tester.idle();
    toggle.onChanged!(true);
    await tester.pumpAndSettle();
    expect(service.submissions, isEmpty);
    expect(find.textContaining('newer or conflicting list'), findsOneWidget);
    expect(find.text('Jana'), findsNothing);
  });

  testWidgets('a linked owner can grant after receiving the key while away', (
    tester,
  ) async {
    final service = _Service(_state(hasKey: false));
    await _open(tester, service);
    expect(find.text('Review proposed first list'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    service.current = _state();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('has not received your signing key yet'),
      findsNothing,
    );
    await tester.tap(find.text('Review proposed first list'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sign and send list'));
    await tester.pumpAndSettle();
    expect(service.submissions.single.single.granteeId, _member);
    expect(find.text('Pending'), findsWidgets);
  });

  testWidgets('reviews the first list and unresolved handles before signing', (
    tester,
  ) async {
    final service = _Service(_state());
    await _open(tester, service);
    await tester.tap(find.text('Review proposed first list'));
    await tester.pumpAndSettle();
    expect(find.text('Jana'), findsOneWidget);
    expect(find.textContaining('CT-GONE-XXXX'), findsOneWidget);
    expect(service.submissions, isEmpty);
    await tester.tap(find.text('Sign and send list'));
    await tester.pumpAndSettle();
    expect(service.submissions.single.single.granteeId, _member);
    expect(find.text('Pending'), findsWidgets);
    await tester.tap(find.text('Resend signed list'));
    await tester.pumpAndSettle();
    expect(service.resends, 1);
    expect(service.submissions, hasLength(1));
  });

  testWidgets('a replaced draft returns the editor to the current grants', (
    tester,
  ) async {
    final sent = _list(2, [_grant]);
    final service = _Service(
      _state(sent: sent, progress: BotDelegationProgress.pending),
    );
    await _open(tester, service);
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    expect(find.byType(BotGrantEditor), findsOneWidget);

    service.updates.add(_bot);
    await tester.pumpAndSettle();
    expect(find.byType(BotGrantEditor), findsOneWidget);

    service.current = _state(
      applied: _list(2, []),
      sent: sent,
      superseded: true,
      progress: BotDelegationProgress.applied,
    );
    service.updates.add(_bot);
    await tester.pumpAndSettle();
    expect(find.byType(BotGrantEditor), findsNothing);
    expect(find.textContaining('replaced your draft'), findsOneWidget);
    expect(find.text('Jana'), findsNothing);
    expect(service.submissions, isEmpty);
  });

  testWidgets('a same-version replacement invalidates an open revocation', (
    tester,
  ) async {
    final sent = _list(2, [_grant]);
    final service = _Service(
      _state(sent: sent, progress: BotDelegationProgress.pending),
    );
    await _open(tester, service);
    await tester.tap(find.text('Revoke all grants'));
    await tester.pumpAndSettle();
    service.current = _state(
      applied: _list(2, []),
      sent: sent,
      superseded: true,
      progress: BotDelegationProgress.applied,
    );
    service.updates.add(_bot);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Revoke all grants'));
    await tester.pumpAndSettle();
    expect(service.submissions, isEmpty);
    expect(find.textContaining('replaced your draft'), findsOneWidget);
    expect(find.text('Jana'), findsNothing);
    expect(find.text('Resend signed list'), findsNothing);
    expect(find.textContaining('newer or conflicting list'), findsOneWidget);
  });

  testWidgets('an incoming first list clears the unsigned proposal', (
    tester,
  ) async {
    final service = _Service(_state());
    await _open(tester, service);
    await tester.tap(find.text('Review proposed first list'));
    await tester.pumpAndSettle();
    expect(find.text('Jana'), findsOneWidget);
    service.current = _state(applied: _list(1, []));
    service.updates.add(_bot);
    await tester.pumpAndSettle();
    expect(find.text('Jana'), findsNothing);
    expect(find.text('Sign and send list'), findsNothing);
    expect(find.textContaining('replaced your draft'), findsNothing);
    expect(service.submissions, isEmpty);
  });

  testWidgets('keeps the applied grant during revocation until confirmation', (
    tester,
  ) async {
    final service = _Service(_state(applied: _list(1, [_grant])));
    await _open(tester, service);
    await tester.tap(find.text('Revoke all grants'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Revoke all grants'));
    await tester.pumpAndSettle();
    expect(service.submissions.single, isEmpty);
    expect(find.text('Jana'), findsOneWidget);
    expect(find.text('Pending'), findsWidgets);

    service.current = _state(
      applied: _list(2, []),
      sent: _list(2, []),
      progress: BotDelegationProgress.applied,
    );
    service.updates.add(_bot);
    await tester.pumpAndSettle();
    expect(find.text('Jana'), findsNothing);
    expect(find.text('No applied signed grants.'), findsOneWidget);
  });

  testWidgets('owner awaiting the key can only read grants', (tester) async {
    await _open(
      tester,
      _Service(_state(hasKey: false, applied: _list(1, [_grant]))),
    );
    expect(find.text('Jana'), findsOneWidget);
    // "Not yet" is shown only while the key is copied to linked devices
    // (C2); as 1.5.0 ships the list is simply read only.
    expect(
      find.textContaining('has not received your signing key yet'),
      identityKeyCopyEnabled ? findsOneWidget : findsNothing,
    );
    for (final action in [
      'Add grant',
      'Edit',
      'Revoke grant',
      'Resend signed list',
    ]) {
      expect(find.text(action), findsNothing);
    }
    for (final tile in tester.widgetList<SwitchListTile>(
      find.byType(SwitchListTile),
    )) {
      expect(tile.onChanged, isNull);
    }
  });

  testWidgets('requires a recipient and available permission in the editor', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _app(
        const BotGrantEditor(
          targets: _targets,
          models: [],
          allowedScopes: {BotScope.chat},
        ),
      ),
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Check the values and try again.'), findsOneWidget);
    expect(
      find.text('Select at least one available permission.'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<FilterChip>(
            find.widgetWithText(FilterChip, 'Receive sensitive forms'),
          )
          .onSelected,
      isNull,
    );
    await tester.tap(
      find.widgetWithText(DropdownButtonFormField<String>, 'Contacts'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Jana').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Start a chat turn'));
    await tester.pumpAndSettle();
    expect(
      find.text('Select at least one available permission.'),
      findsNothing,
    );
    expect(find.text('Check the values and try again.'), findsNothing);
  });

  testWidgets('saves a space grant limited to one private channel and model', (
    tester,
  ) async {
    final service = _Service(_state(applied: _list(1, [])));
    await _open(tester, service);
    await tester.tap(find.text('Add grant'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButtonFormField<GranteeKind>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Space').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Studio').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilterChip, 'Models'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ExpansionTile, 'Models'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Studio model'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Limit to these conversations'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Private room'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Also allow direct messages'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    final grant = service.submissions.single.single;
    expect(grant.kind, GranteeKind.space);
    expect(grant.granteeId, 'space');
    expect(grant.models, ['studio']);
    expect(grant.inConversations, ['group']);
    expect(grant.direct, isTrue);
  });

  for (final (progress, title) in [
    (BotDelegationProgress.pending, 'Pending'),
    (BotDelegationProgress.partial, 'Partially applied'),
    (BotDelegationProgress.applied, 'Applied'),
    (
      BotDelegationProgress.appliedDeliveryPending,
      'Applied with delivery pending',
    ),
    (BotDelegationProgress.rejected, 'Rejected'),
  ]) {
    testWidgets('reports ${progress.name} for the submitted version', (
      tester,
    ) async {
      await _open(
        tester,
        _Service(
          _state(
            applied: _list(1, [_grant]),
            sent: _list(2, []),
            progress: progress,
          ),
        ),
      );
      expect(find.text(title), findsWidgets);
      expect(find.text('List version 2'), findsOneWidget);
      if (progress == BotDelegationProgress.rejected) {
        expect(find.textContaining('Synchronize their clocks'), findsOneWidget);
        expect(find.textContaining('Bot clock:'), findsOneWidget);
        expect(find.text('Jana'), findsOneWidget);
      }
    });
  }

  for (final (reason, detail, expected) in [
    ('bad_signature', null, 'could not verify the signature'),
    ('wrong_bot', null, 'names another bot'),
    ('wrong_owner', null, 'names another owner'),
    ('not_canonical', null, 'invalid format or is too large'),
    ('stale_version', null, 'newer or conflicting list'),
    ('clock_skew', null, 'Synchronize their clocks'),
    ('invalid_grant', 'limit', 'Reduce the number of grants'),
    ('invalid_grant', 'root_unverified', 'verify the root owner key'),
    ('invalid_grant', 'not_a_member', 'Add the bot'),
    ('invalid_grant', 'bad_in', 'Choose a conversation'),
    ('invalid_grant', 'unisolated', 'Agent tools, sensitive forms'),
    ('invalid_grant', 'malformed', 'Check the values'),
    ('invalid_grant', '/private/secret', 'Check the values'),
  ]) {
    testWidgets('localizes $reason $detail safely', (tester) async {
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: DelegationRejection(reason: reason, detail: detail),
          ),
        ),
      );
      expect(find.textContaining(expected), findsOneWidget);
      expect(find.textContaining('/private/secret'), findsNothing);
    });
  }

  for (final (mode, title) in [
    (null, 'Isolation status unavailable'),
    (BotIsolationMode.verified, 'Isolation verified'),
    (BotIsolationMode.unisolated, 'Isolation disabled'),
    (BotIsolationMode.notApplicable, 'No local model process'),
  ]) {
    testWidgets('reports isolation mode $mode', (tester) async {
      await tester.pumpWidget(
        _app(
          Scaffold(
            body: BotIsolationReport(
              status: mode == null
                  ? null
                  : BotIsolationStatus(
                      mode: mode,
                      backend: 'bwrap',
                      checkedAt: 1765270800000,
                    ),
            ),
          ),
        ),
      );
      expect(find.text(title), findsOneWidget);
      if (mode != null) {
        expect(find.text('Last reported by the bot'), findsOneWidget);
        expect(find.text('bwrap'), findsOneWidget);
      }
      if (mode == BotIsolationMode.unisolated) {
        expect(
          find.textContaining('Agent tools, sensitive forms'),
          findsOneWidget,
        );
      }
    });
  }

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets('pumps delegation status in ${locale.languageCode}', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          const Scaffold(
            body: BotIsolationReport(
              status: BotIsolationStatus(mode: BotIsolationMode.unisolated),
            ),
          ),
          locale.languageCode,
        ),
      );
      await tester.pumpAndSettle();
      final context = tester.element(find.byType(BotIsolationReport));
      final l10n = AppLocalizations.of(context);
      expect(find.text(l10n.delegationUnisolated), findsOneWidget);
      expect(
        Directionality.of(context),
        locale.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      );
    });
  }

  testWidgets('directory offers a route only for an authenticated owner key', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final service = _Service(_state(mine: false, answered: false));
    addTearDown(service.close);
    final contact = Contact(
      deviceId: _bot,
      userHandle: 'CT-BOTS-XXXX',
      identityKey: Uint8List(32),
      verified: false,
      addedAt: DateTime(2026),
      isBot: true,
      nameChangedAt: 0,
    );
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider.value(value: db),
          Provider<BotDelegationService>.value(value: service),
        ],
        child: _app(Scaffold(body: BotDelegationDirectory(bot: contact))),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(ListTile), findsNothing);
    service.current = _state(mine: false);
    service.updates.add(_bot);
    await tester.pumpAndSettle();
    expect(find.byType(ListTile), findsNothing);
    service.current = _state(mine: false, mismatch: true);
    service.updates.add(_bot);
    await tester.pumpAndSettle();
    expect(find.textContaining('pinned a different owner key'), findsOneWidget);
    expect(tester.widget<ListTile>(find.byType(ListTile)).onTap, isNull);
    service.current = _state();
    service.updates.add(_bot);
    await tester.pumpAndSettle();
    expect(tester.widget<ListTile>(find.byType(ListTile)).onTap, isNotNull);
  });
}

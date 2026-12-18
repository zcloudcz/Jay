import 'package:calltype/features/contacts/contacts_controller.dart';
import 'package:calltype/features/spaces/migration_recovery_screen.dart';
import 'package:calltype/features/spaces/space_controller.dart';
import 'package:calltype/features/spaces/space_directory.dart';
import 'package:calltype/features/spaces/space_error.dart';
import 'package:calltype/features/spaces/space_invite_screens.dart';
import 'package:calltype/features/spaces/space_management.dart';
import 'package:calltype/features/spaces/space_models.dart';
import 'package:calltype/l10n/l10n.dart';
import 'package:calltype_core/messaging/space_invite.dart';
import 'package:calltype_core/messaging/space_state.dart';
import 'package:calltype_core/spaces/canvas_service.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:calltype_core/storage/migration_failure.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../helpers/localized_app.dart';

const _space = 'studio';
const _general = 'general';
const _private = 'private';
const _bot = 'reviewer';

class _InviterProfiles extends ChangeNotifier implements ContactsController {
  PeerProfile? profile;

  @override
  PeerProfile? peerProfile(String deviceId) =>
      deviceId == 'owner' ? profile : null;

  void update(String? name) {
    profile = PeerProfile(
      handle: 'CT-OWNER',
      displayName: name,
      isBot: false,
      fetchedAt: DateTime.utc(2026),
    );
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class ScreenSpaces extends ChangeNotifier implements SpaceController {
  ScreenSpaces({
    this.role = 'owner',
    this.previewError,
    this.inviterName = 'Pat',
  });

  final String? inviterName;
  final String role;
  final SpaceFailure? previewError;
  final link = SpaceInviteLink.generate().toUri();
  String? savedName;
  String? archivedChannel;
  (String, String, String)? removedMember;
  int createCalls = 0;
  int syncCalls = 0;

  @override
  bool get supported => true;

  // No canvas runtime in these layout tests: the canvas action stays hidden.
  @override
  CanvasService? get canvas => null;

  @override
  SpaceFailure? get lastSyncError => null;

  @override
  List<SpaceListItem> get removedSpaces => const [];

  @override
  List<SpaceListItem> get spaces => const [
    SpaceListItem(
      spaceId: _space,
      role: 'owner',
      keyState: SpaceKeyState.ready,
      sortOrder: 0,
      memberCount: 2,
      state: SpaceState(name: 'Studio'),
      unread: 2,
    ),
  ];

  @override
  SpaceDetail? detail(String id) => id != _space
      ? null
      : SpaceDetail(
          spaceId: _space,
          state: const SpaceState(
            name: 'Studio',
            categories: [SpaceCategory(id: 'work', name: 'Work')],
          ),
          role: role,
          keyState: SpaceKeyState.ready,
          settings: const SpaceSettings(
            membersCanCreateChannels: true,
            membersCanInvite: false,
            canvasEdit: 'admins',
            botsEditCanvas: false,
          ),
          channels: [
            const SpaceChannelRow(
              groupId: _general,
              name: 'General',
              visibility: 'open',
              isMember: true,
              isDefault: true,
            ),
            SpaceChannelRow(
              groupId: _private,
              visibility: 'private',
              isMember: false,
              category: 'work',
              unread: 3,
              archived: archivedChannel == _private,
            ),
          ],
          people: [
            SpaceMemberRow(
              identityId: 'owner',
              role: role,
              userHandle: 'CT-OWNER',
              isSelf: true,
            ),
          ],
          bots: const [
            SpaceMemberRow(
              identityId: _bot,
              role: 'member',
              userHandle: 'CT-BOT',
              displayName: 'Reviewer',
              profileName: 'Hermes',
              isBot: true,
            ),
          ],
          defaultChannelId: _general,
          capacity: const SpaceCapacity(members: 2, devices: 8, channels: 2),
          fresh: true,
        );

  @override
  Future<SpaceDetail?> loadDetail(
    String spaceId, {
    bool refresh = true,
  }) async => detail(spaceId);

  @override
  Future<SpaceJoinPreviewData> previewInvite(String link) async {
    if (previewError case final error?) throw error;
    if (SpaceInviteLink.parse(link) == null) {
      throw const SpaceFailure(SpaceError.invalidLink);
    }
    return SpaceJoinPreviewData(
      spaceId: _space,
      memberCount: 2,
      inviterId: 'owner',
      inviterName: inviterName,
      state: const SpaceState(name: 'Studio'),
    );
  }

  @override
  Future<List<SpaceInviteRow>> invites(String id) async => [
    SpaceInviteRow(
      inviteId: 'active',
      createdBy: 'owner',
      uses: 1,
      maxUses: 25,
      allowBots: false,
      revoked: false,
      stale: false,
      hasSecret: true,
      link: link,
    ),
    const SpaceInviteRow(
      inviteId: 'missing',
      createdBy: 'owner',
      uses: 0,
      allowBots: false,
      revoked: false,
      stale: false,
      hasSecret: false,
    ),
    SpaceInviteRow(
      inviteId: 'paused',
      createdBy: 'owner',
      uses: 0,
      allowBots: false,
      revoked: false,
      stale: true,
      hasSecret: true,
      link: link,
    ),
  ];

  @override
  Future<String> createSpace({
    required String name,
    required String defaultChannelName,
    String description = '',
    String? emoji,
  }) async {
    createCalls++;
    throw const SpaceFailure(SpaceError.offline);
  }

  @override
  Future<void> sync() async {
    syncCalls++;
  }

  @override
  Future<void> updateSpace(
    String id, {
    String? name,
    String? description,
    String? emoji,
    bool clearEmoji = false,
  }) async {
    savedName = name;
  }

  @override
  Future<void> setChannelArchived(
    String space,
    String channel, {
    required bool archived,
  }) async {
    archivedChannel = archived ? channel : null;
    notifyListeners();
  }

  @override
  Future<void> removeChannelMember(
    String spaceId,
    String groupId,
    String identityId,
  ) async {
    removedMember = (spaceId, groupId, identityId);
  }

  @override
  Future<SpaceChannelRoster?> channelRoster(
    String spaceId,
    String groupId,
  ) async {
    final space = detail(spaceId)!;
    final channel = space.channels.singleWhere((c) => c.groupId == groupId);
    return SpaceChannelRoster.of(
      space,
      channel,
      channel.isMember
          ? {'owner', if (removedMember != (spaceId, groupId, _bot)) _bot}
          : null,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _pump(
  WidgetTester tester,
  Widget screen,
  ScreenSpaces controller, {
  required Locale locale,
  required double width,
}) async {
  tester.view.physicalSize = Size(width, 850);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    ChangeNotifierProvider<SpaceController>.value(
      value: controller,
      child: localizedApp(home: screen, locale: locale),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final (width, locale) in [
    (390.0, const Locale('cs')),
    (1280.0, const Locale('de')),
    (390.0, const Locale('ar')),
    (1280.0, const Locale('xx')),
  ]) {
    testWidgets('directory and channel list lay out at $width in $locale', (
      tester,
    ) async {
      final controller = ScreenSpaces();
      addTearDown(controller.dispose);
      await _pump(
        tester,
        SpaceShell(
          uri: Uri(path: '/spaces'),
          child: const SpaceDirectory(),
        ),
        controller,
        locale: locale,
        width: width,
      );
      expect(find.text('Studio'), findsWidgets);
      expect(
        find.byType(NavigationBar),
        width < 720 ? findsOneWidget : findsNothing,
      );
      final l = tester.element(find.byType(SpaceDirectory)).l10n;
      expect(
        l.localeName,
        locale.languageCode == 'xx' ? 'en' : locale.languageCode,
      );

      await _pump(
        tester,
        const SpaceChannelList(spaceId: _space),
        controller,
        locale: locale,
        width: width,
      );
      expect(find.text('General'), findsOneWidget);
      expect(find.text(l.spacePrivate), findsOneWidget);
      final private = tester.widget<ListTile>(
        find.ancestor(
          of: find.text(l.spacePrivate),
          matching: find.byType(ListTile),
        ),
      );
      expect(private.onTap, isNull);
      await tester.tap(find.text('Work'));
      await tester.pumpAndSettle();
      expect(find.text(l.spacePrivate), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  for (final width in [390.0, 1280.0]) {
    testWidgets(
      'linked owner manages members, settings and invites at $width',
      (tester) async {
        final controller = ScreenSpaces();
        addTearDown(controller.dispose);
        Future<void> show(Widget screen) => _pump(
          tester,
          screen,
          controller,
          locale: const Locale('en'),
          width: width,
        );

        await show(
          const SpaceManagement(
            spaceId: _space,
            page: SpaceManagementPage.members,
          ),
        );
        expect(find.text('Reviewer'), findsOneWidget);
        expect(find.text('BOT'), findsOneWidget);
        expect(find.textContaining('Hermes · CT-BOT'), findsOneWidget);
        expect(find.textContaining('CT-OWNER'), findsOneWidget);
        expect(find.byTooltip(l10nEn.commonAdd), findsOneWidget);

        await show(
          const SpaceManagement(
            spaceId: _space,
            page: SpaceManagementPage.settings,
          ),
        );
        expect(
          tester
              .widgetList<SwitchListTile>(find.byType(SwitchListTile))
              .every((tile) => tile.onChanged != null),
          isTrue,
        );
        expect(find.text(l10nEn.spaceDelete), findsOneWidget);

        await show(const SpaceInvitesScreen(spaceId: _space));
        expect(
          find.textContaining(l10nEn.spaceInviteOtherDevice),
          findsOneWidget,
        );
        expect(find.textContaining(l10nEn.spaceStaleInvite), findsOneWidget);
        expect(find.byTooltip(l10nEn.spaceInviteQr), findsOneWidget);
        expect(find.byTooltip(l10nEn.spaceRevoke), findsNWidgets(3));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('linked ordinary member may leave but cannot manage settings', (
    tester,
  ) async {
    final controller = ScreenSpaces(role: 'member');
    addTearDown(controller.dispose);
    await _pump(
      tester,
      const SpaceManagement(
        spaceId: _space,
        page: SpaceManagementPage.settings,
      ),
      controller,
      locale: const Locale('en'),
      width: 390,
    );
    expect(find.text(l10nEn.spaceLeave), findsOneWidget);
    expect(find.text(l10nEn.spaceDelete), findsNothing);
    for (final tile in tester.widgetList<SwitchListTile>(
      find.byType(SwitchListTile),
    )) {
      expect(tile.onChanged, isNull);
    }
  });

  testWidgets('settings keeps the edit on the S09 action path', (tester) async {
    final controller = ScreenSpaces();
    addTearDown(controller.dispose);
    await _pump(
      tester,
      const SpaceManagement(
        spaceId: _space,
        page: SpaceManagementPage.settings,
      ),
      controller,
      locale: const Locale('en'),
      width: 390,
    );
    await tester.tap(find.text(l10nEn.spaceEdit));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, 'Studio East');
    await tester.tap(find.text(l10nEn.commonSave));
    await tester.pumpAndSettle();
    expect(controller.savedName, 'Studio East');
  });

  testWidgets(
    'an uncertain create retries the outbox instead of issuing another create',
    (tester) async {
      final controller = ScreenSpaces();
      addTearDown(controller.dispose);
      await _pump(
        tester,
        const SpaceDirectory(),
        controller,
        locale: const Locale('en'),
        width: 1280,
      );
      await tester.tap(find.widgetWithText(FilledButton, l10nEn.spaceCreate));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField).first, 'Workshop');
      await tester.tap(find.widgetWithText(FilledButton, l10nEn.commonSave));
      await tester.pumpAndSettle();
      expect(find.text('Workshop'), findsOneWidget);
      expect(find.text(l10nEn.spacePendingCreate), findsOneWidget);
      expect(controller.createCalls, 1);
      await tester.tap(find.widgetWithText(FilledButton, l10nEn.commonRetry));
      await tester.pumpAndSettle();
      expect(controller.createCalls, 1);
      expect(controller.syncCalls, 1);
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  testWidgets('linked owner can remove a bot from an open channel', (
    tester,
  ) async {
    final controller = ScreenSpaces();
    addTearDown(controller.dispose);
    await _pump(
      tester,
      const SpaceManagement(
        spaceId: _space,
        page: SpaceManagementPage.channel,
        groupId: _general,
      ),
      controller,
      locale: const Locale('en'),
      width: 390,
    );
    expect(find.text(l10nEn.spaceChannelOpenPeopleNote), findsOneWidget);
    expect(find.byKey(const ValueKey('channel-add-people')), findsNothing);
    expect(
      find.byKey(const ValueKey('channel-remove-reviewer')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('channel-add-bot')), findsNothing);
    expect(find.byKey(const ValueKey('channel-bot-talk')), findsOneWidget);
    expect(find.textContaining('Hermes · CT-BOT'), findsOneWidget);
    final remove = find.byKey(const ValueKey('channel-remove-reviewer'));
    await tester.ensureVisible(remove);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(FilledButton, l10nEn.spaceRemoveMember),
    );
    await tester.pumpAndSettle();
    expect(controller.removedMember, (_space, _general, _bot));
    expect(remove, findsNothing);
    expect(find.byKey(const ValueKey('channel-add-bot')), findsOneWidget);
  });

  testWidgets('linked member sees channel names without management actions', (
    tester,
  ) async {
    final controller = ScreenSpaces(role: 'member');
    addTearDown(controller.dispose);
    await _pump(
      tester,
      const SpaceManagement(
        spaceId: _space,
        page: SpaceManagementPage.channel,
        groupId: _general,
      ),
      controller,
      locale: const Locale('en'),
      width: 390,
    );
    expect(find.text('Reviewer'), findsOneWidget);
    expect(find.textContaining('Hermes · CT-BOT'), findsOneWidget);
    expect(find.textContaining('CT-OWNER'), findsOneWidget);
    expect(find.byKey(const ValueKey('channel-remove-reviewer')), findsNothing);
    expect(find.byKey(const ValueKey('channel-add-bot')), findsNothing);
    expect(find.byKey(const ValueKey('channel-add-people')), findsNothing);
  });

  testWidgets('a manager can archive a private channel without opening it', (
    tester,
  ) async {
    final controller = ScreenSpaces();
    addTearDown(controller.dispose);
    await _pump(
      tester,
      const SpaceManagement(
        spaceId: _space,
        page: SpaceManagementPage.channel,
        groupId: _private,
      ),
      controller,
      locale: const Locale('en'),
      width: 390,
    );
    expect(find.text(l10nEn.spaceChannelMembersUnknown), findsOneWidget);
    await tester.tap(find.text(l10nEn.spaceArchive));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, l10nEn.spaceArchive));
    await tester.pumpAndSettle();
    expect(controller.archivedChannel, _private);
    expect(find.text(l10nEn.spaceRestore), findsOneWidget);
  });

  for (final (failure, message) in [
    (const SpaceFailure(SpaceError.invalidLink), l10nEn.spaceInvalidLink),
    (const SpaceFailure(SpaceError.inviteUnusable), l10nEn.spaceInvalidInvite),
    (const SpaceFailure(SpaceError.spaceFull), l10nEn.spaceFull),
    (const SpaceFailure(SpaceError.deviceLimit), l10nEn.spaceDeviceLimit),
    (const SpaceFailure(SpaceError.botsNotAllowed), l10nEn.spaceBotsDenied),
    (
      const SpaceFailure(SpaceError.businessConversationRequired),
      l10nEn.spaceBusinessRequired,
    ),
    (
      const SpaceFailure(
        SpaceError.rateLimited,
        retryAfter: Duration(seconds: 12),
      ),
      l10nEn.spaceRetryDelay(12),
    ),
  ]) {
    testWidgets('join shows ${failure.error} with another attempt available', (
      tester,
    ) async {
      final controller = ScreenSpaces(previewError: failure);
      addTearDown(controller.dispose);
      await _pump(
        tester,
        SpaceJoinScreen(incomingLink: controller.link),
        controller,
        locale: const Locale('en'),
        width: 390,
      );
      expect(find.text(message), findsOneWidget);
      expect(
        find.widgetWithText(TextButton, l10nEn.commonRetry),
        findsOneWidget,
      );
    });
  }

  testWidgets(
    'blank inviter name falls back to the handle until a profile arrives',
    (tester) async {
      final controller = ScreenSpaces(inviterName: '  ');
      final profiles = _InviterProfiles()..update(null);
      addTearDown(controller.dispose);
      addTearDown(profiles.dispose);
      await _pump(
        tester,
        ChangeNotifierProvider<ContactsController>.value(
          value: profiles,
          child: SpaceJoinScreen(incomingLink: controller.link),
        ),
        controller,
        locale: const Locale('en'),
        width: 390,
      );
      expect(find.text(l10nEn.spaceInvitedBy('CT-OWNER')), findsOneWidget);
      profiles.update('Pat');
      await tester.pumpAndSettle();
      expect(find.text(l10nEn.spaceInvitedBy('Pat')), findsOneWidget);
      expect(find.textContaining('CT-OWNER'), findsNothing);
    },
  );

  testWidgets('an unknown inviter leaves no empty attribution or raw id', (
    tester,
  ) async {
    final controller = ScreenSpaces(inviterName: '  ');
    addTearDown(controller.dispose);
    await _pump(
      tester,
      SpaceJoinScreen(incomingLink: controller.link),
      controller,
      locale: const Locale('en'),
      width: 390,
    );
    expect(find.textContaining(l10nEn.spaceInvitedBy('').trim()), findsNothing);
    expect(find.widgetWithText(FilledButton, l10nEn.spaceJoin), findsOneWidget);
  });

  testWidgets('linked device can join from an invite preview', (tester) async {
    final controller = ScreenSpaces();
    addTearDown(controller.dispose);
    await _pump(
      tester,
      SpaceJoinScreen(incomingLink: controller.link),
      controller,
      locale: const Locale('en'),
      width: 1280,
    );
    expect(find.text('Studio'), findsOneWidget);
    expect(find.text(l10nEn.spaceInvitedBy('Pat')), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, l10nEn.spaceJoin),
          )
          .onPressed,
      isNotNull,
    );
  });

  testWidgets(
    'migration recovery retries and exports only the typed diagnostic',
    (tester) async {
      final exported = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          exported.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      var retries = 0;
      await tester.pumpWidget(
        localizedApp(
          home: MigrationRecoveryScreen(
            failure: const MigrationFailure(
              fromVersion: 10,
              toVersion: 11,
              step: 'v11',
              errorClass: 'StateError',
              cause: 'private data',
            ),
            retry: () async {
              retries++;
            },
          ),
        ),
      );
      await tester.tap(find.text(l10nEn.spaceExportDiagnostic));
      await tester.pumpAndSettle();
      expect(
        exported.single,
        '{"fromVersion":10,"toVersion":11,"step":"v11","errorClass":"StateError"}',
      );
      await tester.tap(find.text(l10nEn.commonRetry));
      await tester.pumpAndSettle();
      expect(retries, 1);
      expect(find.text(l10nEn.spaceRecoveryTitle), findsOneWidget);
    },
  );
}

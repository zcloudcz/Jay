import 'package:calltype/features/spaces/space_controller.dart';
import 'package:calltype/features/spaces/space_directory.dart';
import 'package:calltype/features/spaces/space_models.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/localized_app.dart';
import 'space_node.dart';
import 'space_screens_test.dart' show ScreenSpaces;

class _Channels extends ScreenSpaces {
  _Channels({
    super.role,
    this.allow = false,
    this.key = SpaceKeyState.ready,
    this.bot = false,
    this.full = false,
    this.rotating = false,
  });
  final bool allow, bot, full, rotating;
  final SpaceKeyState key;

  @override
  SpaceDetail detail(String id) {
    final base = super.detail(id)!;
    return SpaceDetail(
      spaceId: id,
      role: role,
      keyState: key,
      state: base.state,
      settings: SpaceSettings(
        membersCanCreateChannels: allow,
        membersCanInvite: false,
        canvasEdit: 'admins',
        botsEditCanvas: false,
      ),
      channels: base.channels,
      people: base.people,
      bots: [
        if (bot)
          const SpaceMemberRow(
            identityId: 'bot',
            role: 'member',
            userHandle: 'CT-BOT',
            isBot: true,
            isSelf: true,
          ),
      ],
      capacity: SpaceCapacity(
        members: 2,
        devices: 2,
        channels: full ? base.capacity.maxChannels : 2,
      ),
      rekeyPending: rotating,
      fresh: true,
    );
  }

  @override
  Future<String> createChannel(
    String spaceId, {
    required String name,
    String description = '',
    String visibility = 'open',
    List<String> memberIds = const [],
    List<String> botIds = const [],
  }) async {
    createCalls++;
    savedName = name;
    return 'new-id';
  }
}

void main() {
  for (final width in [390.0, 800.0, 1280.0]) {
    testWidgets('channel action and menu permissions at $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final (controller, visible, enabled) in [
        (_Channels(), true, true),
        (_Channels(role: 'admin'), true, true),
        (_Channels(role: 'member'), false, false),
        (_Channels(role: 'member', allow: true), true, true),
        (_Channels(role: 'member', allow: true, bot: true), false, false),
        (_Channels(key: SpaceKeyState.listed), false, false),
        (_Channels(key: SpaceKeyState.stale), false, false),
        (_Channels(full: true), true, false),
        (_Channels(rotating: true), true, false),
      ]) {
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          ChangeNotifierProvider<SpaceController>.value(
            key: ObjectKey(controller),
            value: controller,
            child: localizedApp(
              home: Align(
                child: SizedBox(
                  width: width == 390 ? width : 248,
                  child: SpaceChannelList(
                    spaceId: 'studio',
                    embedded: width > 390,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final action = find.widgetWithIcon(
          IconButton,
          Icons.add_comment_outlined,
        );
        expect(action, visible ? findsOneWidget : findsNothing);
        if (visible) {
          expect(tester.widget<IconButton>(action).onPressed != null, enabled);
        }
        await tester.tap(find.byType(PopupMenuButton<String>));
        await tester.pumpAndSettle();
        final item = find.widgetWithText(
          PopupMenuItem<String>,
          l10nEn.channelNew,
        );
        expect(item, visible ? findsOneWidget : findsNothing);
        if (visible) {
          expect(tester.widget<PopupMenuItem<String>>(item).enabled, enabled);
        }
        await tester.tapAt(const Offset(2, 800));
        await tester.pumpAndSettle();
      }
    });
  }

  testWidgets('creation closes the dialog and opens the returned channel', (
    tester,
  ) async {
    final controller = _Channels();
    addTearDown(controller.dispose);
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const SpaceChannelList(spaceId: 'studio'),
        ),
        GoRoute(
          path: '/spaces/studio/channels/new-id',
          builder: (_, _) => const Icon(Icons.done),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<SpaceController>.value(
        value: controller,
        child: localizedApp(router: router),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(l10nEn.channelNew));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, 'Project');
    await tester.tap(find.widgetWithText(FilledButton, l10nEn.commonSave));
    await tester.pumpAndSettle();
    expect(controller.createCalls, 1);
    expect(controller.savedName, 'Project');
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byIcon(Icons.done), findsOneWidget);
  });

  // S2b (1.9.0) with nothing faked between the button and the database
  // (review 2: the test above would pass with the stale list it was
  // written for): the real controller, service and drift database over
  // the in-memory server. The created channel is in the detail and
  // opened as soon as the create returned, and in the list when the user
  // comes back from it. (Another member's open session: space_flow_test,
  // "a created channel is in the open space at once".)
  testWidgets('a channel created from the header is in the list without a '
      'reload', (tester) async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = false,
    );
    await tester.runAsync(() async {
      final server = FakeMultiDeviceServer();
      final owner = await SpaceNode.create(
        server,
        'a0000000-0000-4000-8000-000000000001',
        handle: 'CT-AAAA-0001',
      );
      try {
        await owner.start();
        final spaceId = await owner.spaces.createSpace(
          name: 'Studio',
          defaultChannelName: 'general',
        );
        await owner.spaces.loadDetail(spaceId);
        await owner.spaces.service!.settled();
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (_, _) => SpaceChannelList(spaceId: spaceId),
            ),
            GoRoute(
              path: '/spaces/:space/channels/:channel',
              builder: (_, state) =>
                  Text('opened ${state.pathParameters['channel']}'),
            ),
          ],
        );
        try {
          await tester.pumpWidget(
            ChangeNotifierProvider<SpaceController>.value(
              value: owner.spaces,
              child: localizedApp(router: router),
            ),
          );
          await _pumpUntil(tester, find.byTooltip(l10nEn.channelNew));
          expect(find.textContaining('Project'), findsNothing);
          await tester.tap(find.byTooltip(l10nEn.channelNew));
          await _pumpUntil(tester, find.byType(TextFormField));
          await tester.enterText(find.byType(TextFormField).first, 'Project');
          await tester.tap(
            find.widgetWithText(FilledButton, l10nEn.commonSave),
          );
          await _pumpUntil(tester, find.textContaining('opened '));
          final created = owner.spaces
              .detail(spaceId)!
              .channels
              .singleWhere((c) => c.name == 'Project');
          expect(find.text('opened ${created.groupId}'), findsOneWidget);
          expect(find.byType(AlertDialog), findsNothing);
          // Shown from the create itself: the listing was not fetched yet
          // when the channel was in the detail and opened.
          expect(created.isMember, isTrue);

          router.go('/');
          await _pumpUntil(tester, find.textContaining('Project'));
          expect(find.textContaining('general'), findsWidgets);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          router.dispose();
        }
      } finally {
        await owner.spaces.service?.settled();
        await owner.close();
        await server.close();
        await owner.device.close();
      }
    });
  });
}

// Yield to drift between frames when exercising the real controller.
Future<void> _pumpUntil(WidgetTester tester, Finder finder) async {
  for (var frame = 0; frame < 60; frame++) {
    await Future<void>(() {});
    await tester.pump(const Duration(milliseconds: 50));
    if (finder.evaluate().isNotEmpty) {
      await tester.pump(const Duration(milliseconds: 650));
      return;
    }
  }
  expect(finder, findsWidgets);
}

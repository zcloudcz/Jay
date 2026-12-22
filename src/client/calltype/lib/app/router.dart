import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';

import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/search/message_search.dart' show SearchHit;
import '../core/network/signalr_client.dart';
import '../core/network/group_call_manager.dart';
import '../core/network/webrtc_manager.dart';
import 'package:calltype_core/storage/database.dart';
import '../core/storage/secure_storage.dart';
import '../features/backup/backup_controller.dart';
import '../features/backup/backup_settings_screen.dart';
import '../features/backup/restore_screen.dart';
import 'package:calltype_core/network/channel_dtos.dart' show parseChannelLink;

import '../features/bug_report/bug_report_screen.dart';
import '../features/calls/call_screen.dart';
import '../features/canvas/canvas_screen.dart';
import '../features/calls/group_call_screen.dart';
import '../features/channels/blocked_channels_screen.dart';
import '../features/channels/channel_moderation.dart';
import '../features/channels/channel_create_screen.dart';
import '../features/channels/channel_profile_screen.dart';
import '../features/channels/channel_screen.dart';
import '../features/channels/updates_screen.dart';
import '../features/chat/bot_runs.dart';
import '../features/chat/chat_controller.dart';
import '../features/chat/chat_screen.dart';
import '../features/chat/message_inbox_service.dart';
import '../features/chat/read_sync.dart';
import '../features/chat/resend_service.dart';
import '../features/chat/mentions.dart' show senderLabel;
import '../features/chat_list/chat_list_controller.dart';
import '../features/chat_list/chat_list_screen.dart';
import '../features/contacts/contacts_controller.dart';
import '../features/contacts/bot_link.dart';
import '../features/contacts/contacts_screen.dart';
import '../features/contacts/qr_scanner_screen.dart';
import '../features/bots/new_bot_screen.dart';
import '../features/devices/device_service.dart';
import '../features/devices/devices_screen.dart';
import '../features/devices/link_controllers.dart';
import '../features/devices/link_device_screen.dart';
import '../features/devices/link_ux.dart';
import '../features/groups/bot_talk_controller.dart';
import '../features/groups/bot_talk_screen.dart';
import '../features/groups/group_info_controller.dart';
import '../features/groups/group_info_screen.dart';
import '../features/groups/group_topic_service.dart';
import '../features/groups/group_create_screen.dart';
import '../features/organization/emergency/emergency_controller.dart';
import '../features/organization/emergency/emergency_enroll_screen.dart';
import '../features/organization/emergency/emergency_screen.dart';
import '../features/organization/organization_controller.dart';
import '../features/organization/organization_screen.dart';
import '../features/search/ask_controller.dart';
import '../features/search/search_screen.dart';
import '../features/spaces/space_controller.dart';
import '../features/spaces/space_directory.dart';
import '../features/spaces/space_invite_screens.dart';
import '../features/spaces/space_management.dart';
import '../features/spaces/space_models.dart';
import '../l10n/l10n.dart';
import '../features/spaces/space_ui.dart';
import '../features/threads/thread_chat_host.dart';
import '../features/onboarding/onboarding_controller.dart';
import '../features/onboarding/onboarding_screen.dart';
import '../features/notifications/notifications_screen.dart';
import '../features/settings/media_download_settings_screen.dart';
import '../features/settings/account_deletion.dart';
import '../features/settings/account_screen.dart';
import '../features/privacy/privacy_screen.dart';
import '../features/settings/app_lock_settings_screen.dart';
import '../features/settings/settings_screen.dart';
import '../features/settings/identity_screen.dart';
import 'notification_routes.dart';

/// Central route configuration for the whole app.
///
/// Every screen has a route defined here. Routes read shared dependencies
/// (DB, API client, SignalR) from the provider tree set up in main.dart
/// instead of creating new instances inline. This ensures a single source
/// of truth for all services and proper lifecycle management.
///
/// Route hierarchy:
///   /onboarding       . first-run device setup
///   /onboarding?link=1 - link this device to a phone (link UX)
///   /chats            . main conversation list (initial location)
///   /chats/:id        . single conversation view
///   /chats/:id/search  - search inside that conversation (pops the hit id)
///   /search            - message search over all conversations
///   /contacts          . contact list / discovery
///   /contacts/scan     . QR code scanner for adding contacts
///   /updates           . followed channels ("Updates" tab)
///   /channels/…        . create, profile/:handle, feed/:id, admins/:id, blocked
///   /groups/create     . create a new group chat
///   /call/:id          . active voice/video call screen
///   /group-call/:groupId - group call: ring, in-call grid, end state
///   /settings          . app settings root
///   /settings/lock     . PIN / biometric lock configuration
///   /settings/notifications - notifications on/off, preview, test
///   /settings/account  . account registration & management
///   /settings/backup   . encrypted backup settings
final spaceInviteIntent = SpaceInviteIntent();
final router = createAppRouter(inviteIntent: spaceInviteIntent);

GoRouter createAppRouter({
  String initialLocation = '/chats',
  required SpaceInviteIntent inviteIntent,
}) => GoRouter(
  initialLocation: initialLocation,
  redirect: (context, state) async {
    final inviteRoute = inviteIntent.capture(state.uri);
    if (inviteRoute != null) return inviteRoute;
    // Deep link / QR: calltype://channel/<handle> arrives here as a URI with
    // a custom scheme, which matches no route. Map it to the profile route.
    // The onboarding check still applies on the next redirect pass.
    final channelHandle = parseChannelLink(state.uri.toString());
    if (channelHandle != null) {
      return '/channels/profile/${Uri.encodeComponent(channelHandle)}';
    }
    // calltype://bot/<HANDLE>?start=<payload>: same mapping, to the screen
    // that adds (with confirmation) / opens the bot and pre-fills the chat.
    final botLink = parseBotLink(state.uri.toString());
    if (botLink != null) {
      return botLinkRoute(botLink);
    }
    final storage = context.read<SecureStorage>();
    final id = await storage.getDeviceId();
    final secret = await storage.getDeviceSecret();
    if ((id == null || secret == null) && state.uri.path != '/onboarding') {
      return '/onboarding';
    }
    // Link UX A1/A3: a device registered only to be linked stays on the link
    // screen until the phone has linked it or the user chose "start here".
    // Otherwise a page reload would leave it as an unintended new identity.
    if (state.uri.path != '/onboarding' &&
        await storage.read(linkPendingKey) != null) {
      if (!context.mounted) return null;
      if (!context.read<DeviceService>().isCompanion) return linkFirstRoute;
      // Linked, but the screen closed before it could drop the marker.
      await storage.delete(linkPendingKey);
    }
    if (state.uri.path.startsWith('/settings/backup') &&
        await storage.getAccountId() == null) {
      return '/settings/account';
    }
    if (!context.mounted) return null;
    if (inviteIntent.resumeRoute case final resume?
        when state.uri.path == '/chats') {
      return resume;
    }
    if (state.uri.queryParameters[notificationTapParameter] == 'launch') {
      final query = Map.of(state.uri.queryParameters)
        ..remove(notificationTapParameter);
      pendingNotificationRoute.value = Uri(
        path: state.uri.path,
        queryParameters: query.isEmpty ? null : query,
      ).toString();
      return '/chats';
    }
    if (state.uri.queryParameters[notificationTapParameter] == '1') {
      return resolveNotificationRoute(context, state.uri);
    }
    final segments = state.uri.pathSegments;
    if (segments.length == 2 && segments.first == 'chats') {
      final chats = context.read<ChatListController?>();
      // A cold legacy link may resolve before Home has subscribed to drift.
      if (chats != null && chats.conversations.isEmpty) {
        await chats.loadConversations();
      }
      final row = chats?.conversations
          .where((c) => c.id == segments[1])
          .firstOrNull;
      if (!context.mounted) return null;
      final spaceId = row == null
          ? memberChannel(
              context.read<SpaceController?>(),
              segments[1],
            )?.spaceId
          : row.spaceId;
      if (spaceId != null) {
        return state.uri
            .replace(path: spaceChannelPath(spaceId, segments[1]))
            .toString();
      }
    }
    return null;
  },
  routes: [
    GoRoute(
      path: '/onboarding',
      builder: (context, state) {
        // OnboardingController is scoped to this route so the controller
        // (and its network resources) are disposed when the user navigates away.
        // Reads ApiClient and SecureStorage from the provider tree.
        return ChangeNotifierProvider(
          create: (ctx) => OnboardingController(
            apiClient: ctx.read<ApiClient>(),
            secureStorage: ctx.read<SecureStorage>(),
            // KeyManager is cheap to construct. It is a thin wrapper over
            // SecureStorage, so a route-scoped instance is fine here.
            keyManager: KeyManager(secureStorage: ctx.read<SecureStorage>()),
            onRegistered: (id) async {
              // Read before the await: ctx must not be used across an async gap.
              final connection = ctx.read<SignalRClient>();
              // Before connecting: the inbox routes through the directory from
              // the first queued message on.
              await ctx.read<DeviceService>().open(id);
              connection.setDeviceId(id);
              // Registration is complete even if the first socket attempt fails.
              try {
                await connection.connect();
              } catch (_) {}
            },
            // "Start here" on a device that was emptied to be linked: its
            // group headers come back (see linkStashKey).
            onLinkAbandoned: () async {
              await ctx.read<DeviceService>().restoreLinkStash();
            },
          ),
          child: OnboardingScreen(
            linkFirst:
                isLinkFirstPlatform || state.uri.queryParameters['link'] == '1',
          ),
        );
      },
    ),
    ShellRoute(
      builder: (context, state, child) =>
          SpaceShell(uri: state.uri, child: child),
      routes: [
        GoRoute(
          path: '/chats',
          builder: (context, state) => ChatListScreen(
            notificationUnavailable:
                state.uri.queryParameters[notificationUnavailableParameter] ==
                '1',
          ),
          routes: [
            GoRoute(
              path: ':id',
              builder: (context, state) => _buildChat(
                state.pathParameters['id']!,
                state.extra,
                uri: state.uri,
              ),
              routes: [
                // Search in this chat: the chat screen awaits the tapped hit's
                // message id and jumps there itself (its controller is not
                // reachable from this sibling page).
                GoRoute(
                  path: 'search',
                  builder: (context, state) => _scopedSearch(
                    context,
                    state,
                    state.pathParameters['id']!,
                  ),
                ),
                // Group "Bot conversation" setting. Its own route-scoped
                // controller: it listens to GroupChanged hints only while open.
                GoRoute(
                  path: 'bot-talk',
                  builder: (context, state) =>
                      _botTalk(state.pathParameters['id']!),
                ),
                // Group info (spec 2026-11-13-group-topics row 12): topic,
                // members and roles; own controller, listens to GroupChanged
                // only while open (like bot-talk).
                GoRoute(
                  path: 'info',
                  builder: (context, state) {
                    final id = state.pathParameters['id']!;
                    return ChangeNotifierProvider(
                      create: (ctx) {
                        final directory = ctx.read<DeviceService>().directory;
                        return GroupInfoController(
                          database: ctx.read<AppDatabase>(),
                          apiClient: ctx.read<ApiClient>(),
                          groupId: id,
                          selfDeviceId: directory.selfDeviceId,
                          selfIdentityId: directory.selfIdentityId,
                          topics: ctx.read<GroupTopicService?>(),
                          groupChanged: ctx
                              .read<SignalRClient>()
                              .onGroupChanged,
                        );
                      },
                      child: const GroupInfoScreen(),
                    );
                  },
                ),
              ],
            ),
          ],
        ),
        GoRoute(
          path: '/updates',
          builder: (context, state) => const UpdatesScreen(),
        ),
        GoRoute(
          path: '/spaces',
          builder: (context, state) => const SpaceDirectory(),
          routes: [
            GoRoute(
              path: ':spaceId',
              builder: (context, state) => SpaceChannelList(
                key: ValueKey(state.pathParameters['spaceId']),
                spaceId: state.pathParameters['spaceId']!,
              ),
              routes: [
                for (final (segment, page) in [
                  ('settings', SpaceManagementPage.settings),
                  ('members', SpaceManagementPage.members),
                ])
                  GoRoute(
                    path: segment,
                    builder: (context, state) => SpaceManagement(
                      spaceId: state.pathParameters['spaceId']!,
                      page: page,
                    ),
                  ),
                GoRoute(
                  path: 'invites',
                  builder: (context, state) => SpaceInvitesScreen(
                    spaceId: state.pathParameters['spaceId']!,
                  ),
                ),
                GoRoute(
                  path: 'channels/:groupId/details',
                  builder: (context, state) => SpaceManagement(
                    key: ValueKey(state.pathParameters['groupId']),
                    spaceId: state.pathParameters['spaceId']!,
                    groupId: state.pathParameters['groupId']!,
                    page: SpaceManagementPage.channel,
                  ),
                ),
                GoRoute(
                  path: 'channels/:groupId',
                  builder: (context, state) => _SpaceChatRoute(
                    key: ValueKey(state.pathParameters['groupId']),
                    spaceId: state.pathParameters['spaceId']!,
                    groupId: state.pathParameters['groupId']!,
                    draft: state.extra,
                    uri: state.uri,
                  ),
                  routes: [
                    GoRoute(
                      path: 'search',
                      builder: (context, state) => _scopedSearch(
                        context,
                        state,
                        state.pathParameters['groupId']!,
                      ),
                    ),
                    // "Bot conversation" of a channel (spec
                    // 2026-12-15-mentions-and-channel-members section 6): a
                    // channel is a group, so it is the same screen and the
                    // same `PUT /groups/{id}/bot-talk`. Under the channel's
                    // own path, so Back returns to the channel chat.
                    GoRoute(
                      path: 'bot-talk',
                      builder: (context, state) => _botTalk(
                        state.pathParameters['groupId']!,
                        channel: true,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      ],
    ),
    GoRoute(
      path: '/join',
      builder: (context, state) => const SpaceJoinScreen(),
      routes: [
        GoRoute(
          path: ':inviteId',
          builder: (context, state) => _IncomingSpaceInvite(
            key: ValueKey(state.pathParameters['inviteId']),
            intent: inviteIntent,
            id: state.pathParameters['inviteId']!,
          ),
        ),
      ],
    ),
    GoRoute(
      path: '/search',
      builder: (context, state) => _searchScreen(
        context,
        onOpen: (hit) => _openSearchHit(context, hit),
        onOpenContainer: (hit) => _openSearchHit(context, hit, anchor: false),
      ),
    ),
    GoRoute(
      path: '/bot/:handle',
      builder: (context, state) {
        // Re-validated here: the route can also be reached directly (web URL
        // bar), not only through the redirect above.
        final link = parseBotLink(
          Uri(
            scheme: 'calltype',
            host: 'bot',
            path: '/${state.pathParameters['handle']}',
            queryParameters: state.uri.queryParameters.isEmpty
                ? null
                : state.uri.queryParameters,
          ).toString(),
        );
        return link == null
            ? const ChatListScreen()
            : BotLinkScreen(link: link);
      },
    ),
    GoRoute(
      path: '/contacts',
      builder: (context, state) {
        // ContactsController is already in the provider tree (app-wide),
        // so we don't need to wrap it in a route-scoped provider.
        return const ContactsScreen();
      },
      routes: [
        GoRoute(
          path: 'scan',
          builder: (context, state) =>
              !kIsWeb &&
                  (defaultTargetPlatform == TargetPlatform.windows ||
                      defaultTargetPlatform == TargetPlatform.linux)
              ? const ContactsScreen()
              : const QrScannerScreen(),
        ),
      ],
    ),
    // Channels (public, NOT end-to-end encrypted). ChannelsController is
    // app-wide (main.dart), so these routes need no scoped providers.
    GoRoute(
      path: '/channels/create',
      builder: (context, state) => const ChannelCreateScreen(),
    ),
    GoRoute(
      path: '/channels/blocked',
      builder: (context, state) => const BlockedChannelsScreen(),
    ),
    GoRoute(
      path: '/channels/reports',
      builder: (context, state) => const MyReportsScreen(),
    ),
    GoRoute(
      path: '/channels/profile/:handle',
      builder: (context, state) =>
          ChannelProfileScreen(handle: state.pathParameters['handle']!),
    ),
    GoRoute(
      path: '/channels/feed/:id',
      builder: (context, state) =>
          ChannelScreen(channelId: state.pathParameters['id']!),
    ),
    GoRoute(
      path: '/channels/admins/:id',
      builder: (context, state) =>
          ChannelAdminsScreen(channelId: state.pathParameters['id']!),
    ),
    GoRoute(
      path: '/groups/create',
      builder: (context, state) => GroupCreateScreen(
        organizationId: state.uri.queryParameters['orgId'],
        organizationName: state.uri.queryParameters['orgName'],
        // T6 (spec 2026-11-13-group-topics row 16): "New topic with these
        // members" pre-selects the members of this group.
        membersFromGroupId: state.uri.queryParameters['from'],
        selfIdentityId: context.read<DeviceService>().directory.selfIdentityId,
      ),
    ),
    GoRoute(
      path: '/call/:id',
      builder: (context, state) {
        // WebRTCManager is already in the provider tree (app-wide singleton).
        // The call screen reads it from context rather than creating a new
        // instance, ensuring a single peer connection lifecycle.
        return Builder(
          builder: (context) =>
              CallScreen(webrtcManager: context.read<WebRTCManager>()),
        );
      },
    ),
    GoRoute(
      path: '/group-call/:groupId',
      builder: (context, state) {
        final groupId = state.pathParameters['groupId']!;
        // App-wide manager, like the 1:1 call route. The title is the
        // group's local name (never sent to the server).
        return Builder(
          builder: (context) {
            final conversation = context
                .watch<ChatListController>()
                .conversations
                .where((c) => c.id == groupId)
                .firstOrNull;
            final channel = conversation?.title == null
                ? memberChannel(context.watch<SpaceController?>(), groupId)?.row
                : null;
            return GroupCallScreen(
              manager: context.read<GroupCallManager>(),
              groupId: groupId,
              groupTitle: channel == null
                  ? conversation?.title
                  : channelTitle(context.l10n, channel),
            );
          },
        );
      },
    ),
    GoRoute(
      path: '/settings',
      builder: (context, state) => const SettingsScreen(),
      routes: [
        GoRoute(
          path: 'lock',
          builder: (context, state) {
            // AppLock is in the provider tree. The settings screen reads it.
            return const AppLockSettingsScreen();
          },
        ),
        GoRoute(
          path: 'report-bug',
          builder: (context, state) => const BugReportScreen(),
        ),
        GoRoute(
          path: 'media',
          builder: (context, state) => const MediaDownloadSettingsScreen(),
        ),
        GoRoute(
          path: 'notifications',
          builder: (context, state) => const NotificationsScreen(),
        ),
        GoRoute(
          path: 'identity',
          builder: (context, state) => const IdentityScreen(),
        ),
        // Spec 2026-11-09-bot-factory (B7): the app only prepares the setup
        // command; no server call, no key entered in the app.
        GoRoute(
          path: 'bots',
          builder: (context, state) => const BotsScreen(),
          routes: [
            GoRoute(
              path: 'new',
              builder: (context, state) => const NewBotScreen(),
            ),
          ],
        ),
        GoRoute(
          path: 'devices',
          builder: (context, state) => const DevicesScreen(),
          routes: [
            GoRoute(
              path: 'link',
              builder: (context, state) => ChangeNotifierProvider(
                create: (ctx) {
                  final controller = CompanionLinkController(
                    database: ctx.read<AppDatabase>(),
                    devices: ctx.read<DeviceService>(),
                    keyManager: ctx.read<KeyManager>(),
                    signalRClient: ctx.read<SignalRClient>(),
                  );
                  unawaited(controller.start());
                  return controller;
                },
                child: const LinkDeviceScreen(),
              ),
            ),
          ],
        ),
        GoRoute(
          path: 'account',
          builder: (context, state) {
            // AccountScreen reads ApiClient from the provider tree.
            return const AccountScreen();
          },
          routes: [
            // Spec 2026-11-14-go-live A1; also the target the web deletion
            // page links to (app.jaychat.app/settings/account/delete).
            GoRoute(
              path: 'delete',
              builder: (context, state) => const DeleteAccountScreen(),
            ),
          ],
        ),
        GoRoute(
          path: 'privacy',
          builder: (context, state) => const PrivacyScreen(),
          routes: [
            GoRoute(
              path: 'blocked',
              builder: (context, state) => const BlockedUsersScreen(),
            ),
          ],
        ),
        GoRoute(
          path: 'organization',
          builder: (context, state) => ChangeNotifierProvider(
            // load() is NOT chained here: it can hit `mfa_required`, and the
            // screen must wire OrganizationController.promptForMfa (which
            // needs a BuildContext for the dialog) before the first call.
            create: (ctx) =>
                OrganizationController(apiClient: ctx.read<ApiClient>()),
            child: const OrganizationScreen(),
          ),
          routes: [
            GoRoute(
              path: 'emergency',
              builder: (context, state) {
                final organizationId = state.uri.queryParameters['orgId']!;
                return ChangeNotifierProvider(
                  create: (ctx) => EmergencyController(
                    apiClient: ctx.read<ApiClient>(),
                    organizationId: organizationId,
                  ),
                  child: EmergencyScreen(organizationId: organizationId),
                );
              },
            ),
            GoRoute(
              path: 'emergency-enroll',
              builder: (context, state) => ChangeNotifierProvider(
                create: (ctx) => EmergencyEnrollController(
                  apiClient: ctx.read<ApiClient>(),
                  database: ctx.read<AppDatabase>(),
                ),
                child: const EmergencyEnrollScreen(),
              ),
            ),
          ],
        ),
        GoRoute(
          path: 'backup',
          builder: (context, state) {
            // BackupController is scoped to this route because it holds
            // operation-specific state (progress, errors) that should reset
            // when the user navigates away and back.
            return const _BackupRoute(restore: false);
          },
          routes: [
            GoRoute(
              path: 'restore',
              builder: (context, state) {
                return const _BackupRoute(restore: true);
              },
            ),
          ],
        ),
      ],
    ),
  ],
);

class _BackupRoute extends StatefulWidget {
  const _BackupRoute({required this.restore});
  final bool restore;
  @override
  State<_BackupRoute> createState() => _BackupRouteState();
}

class _BackupRouteState extends State<_BackupRoute> {
  late Future<String?> _account;
  @override
  void initState() {
    super.initState();
    _account = context.read<SecureStorage>().getAccountId();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<String?>(
    future: _account,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const Scaffold(body: Center(child: CircularProgressIndicator()));
      }
      if (snapshot.hasError || snapshot.data == null) {
        return const AccountScreen();
      }
      return ChangeNotifierProvider(
        create: (ctx) => BackupController(
          database: ctx.read<AppDatabase>(),
          apiClient: ctx.read<ApiClient>(),
          accountId: snapshot.data!,
        ),
        child: widget.restore
            ? const RestoreScreen()
            : const BackupSettingsScreen(),
      );
    },
  );
}

void _openSearchHit(BuildContext context, SearchHit hit, {bool anchor = true}) {
  final space = hit.spaceId;
  final path = space == null
      ? '/chats/${hit.conversationId}'
      : spaceChannelPath(space, hit.conversationId);
  final root = hit.threadRootId;
  if (root == null) {
    context.push(path, extra: anchor ? JumpToMessage(hit.messageId) : null);
  } else {
    context.push(
      Uri(
        path: path,
        queryParameters: {'thread': root, if (anchor) 'message': hit.messageId},
      ).toString(),
    );
  }
}

Widget _scopedSearch(BuildContext context, GoRouterState state, String id) {
  final thread = state.uri.queryParameters['thread'];
  void open(SearchHit hit, {required bool anchor}) {
    if (hit.conversationId == id && hit.threadRootId == thread) {
      context.pop(anchor ? hit.messageId : null);
    } else {
      // Removing the preset can surface hits outside the original timeline.
      _openSearchHit(context, hit, anchor: anchor);
    }
  }

  return _searchScreen(
    context,
    conversationId: id,
    threadRootId: thread,
    threadTitle: state.extra is String ? state.extra as String : null,
    onOpen: (hit) => open(hit, anchor: true),
    onOpenContainer: (hit) => open(hit, anchor: false),
  );
}

/// The message search page with its names resolved from the providers
/// (spec 2026-11-08-chat-extras); [conversationId] limits it to one chat.
Widget _searchScreen(
  BuildContext context, {
  String? conversationId,
  String? threadRootId,
  String? threadTitle,
  required void Function(SearchHit hit) onOpen,
  required void Function(SearchHit hit) onOpenContainer,
}) {
  final contacts = context.read<ContactsController>().contacts;
  final conversations = context.read<ChatListController>().conversations;
  final database = context.read<AppDatabase>();
  final identity = context.read<DeviceService>().directory.selfIdentityId;
  final signal = context.read<SignalRClient?>();
  final api = context.read<ApiClient?>();
  return SearchScreen(
    database: database,
    myIdentityId: identity,
    conversationId: conversationId,
    threadRootId: threadRootId,
    threadTitle: threadTitle,
    connection: signal,
    isOnline: signal == null ? null : () => signal.connected,
    ask: api == null || signal == null
        ? null
        : () => AskController(
            database: database,
            selfIdentityId: identity,
            roster: ApiAskRoster(api),
            dataNoteOf: (id) async => (await api.getBotMenu(id)).run?.data,
            send: (ask) async {
              if (!signal.connected) throw StateError('Offline');
              final sender = _chatController(context, ask.botId);
              try {
                // A committed outbox row owns delivery retries and its message id.
                await sender.sendAsk(ask);
              } finally {
                sender.dispose();
              }
            },
          ),
    onBotOpen: (id) => context.go('/chats/$id'),
    conversationTitle: (id) {
      final conversation = conversations.where((c) => c.id == id).firstOrNull;
      final contact = contacts.where((c) => c.deviceId == id).firstOrNull;
      return conversation?.title ??
          contact?.displayName ??
          contact?.userHandle ??
          id;
    },
    senderName: (id) => senderLabel(id, members: const [], contacts: contacts),
    onOpen: onOpen,
    onOpenContainer: onOpenContainer,
  );
}

/// A chat controller for sending into conversation [id] from outside its
/// screen (the bug report sends a file to the support bot). The caller
/// disposes it.
ChatController chatControllerFor(BuildContext ctx, String id) =>
    _chatController(ctx, id);

ChatController _chatController(BuildContext ctx, String id, {String? root}) {
  final devices = ctx.read<DeviceService>();
  final contacts = ctx.read<ContactsController>();
  return ChatController(
    database: ctx.read<AppDatabase>(),
    signalRClient: ctx.read<SignalRClient>(),
    sessionManager: ctx.read<SessionManager>(),
    inbox: ctx.read<MessageInboxService>(),
    apiClient: ctx.read<ApiClient>(),
    conversationId: id,
    threadRootId: root,
    autoMarkRead: false,
    directory: devices.directory,
    // Replying in a 1:1 chat adds the peer as a contact (spec
    // 2026-11-09-contacts-from-replies). Fire-and-forget from
    // the root zone: it must never delay or fail the send.
    onOwnSend: (messageId) =>
        Zone.root.run(() => unawaited(contacts.addPeerOnReply(messageId))),
    // Never takes the processing queue, so fire-and-forget is
    // safe from inside a send.
    onMissingOwnDevice: (d) => unawaited(devices.reportVanishedCompanions([d])),
    onStale: devices.reportStaleFanout,
    // Absent in widget tests that build the router alone.
    resend: ctx.read<ResendService?>(),
    readSync: ctx.read<ReadStateService?>(),
    runQueries: ctx.read<BotRunQueries?>(),
    // A member added or removed elsewhere (channel details) refreshes the
    // open chat's mention suggestions and bot commands.
    groupChanged: ctx.read<SignalRClient>().onGroupChanged,
  );
}

/// The "Bot conversation" settings of the group or channel [groupId], with
/// its own route-scoped controller (it listens to GroupChanged hints only
/// while open).
Widget _botTalk(String groupId, {bool channel = false}) =>
    ChangeNotifierProvider(
      create: (ctx) => BotTalkController(
        apiClient: ctx.read<ApiClient>(),
        groupId: groupId,
        // Admin rights belong to the identity (1.5.0): a companion of an
        // admin edits too.
        selfDeviceId: ctx.read<DeviceService>().directory.selfDeviceId,
        selfIdentityId: ctx.read<DeviceService>().directory.selfIdentityId,
        groupChanged: ctx.read<SignalRClient>().onGroupChanged,
      ),
      child: BotTalkScreen(channel: channel),
    );

Widget _buildChat(
  String id,
  Object? draft, {
  required Uri uri,
  String? channelTitle,
  String? readOnlyMessage,
  String? detailsRoute,
  String? botTalkRoute,
  void Function(BuildContext)? showCanvas,
}) {
  // ChatController is scoped to this route because it subscribes to the
  // SignalR message stream for ONE conversation and must cancel
  // that subscription when the user navigates away (auto-dispose
  // via ChangeNotifierProvider).
  ChatController create(BuildContext ctx, {String? root}) {
    final controller = _chatController(ctx, id, root: root);
    if (root != null) {
      if (uri.queryParameters['message'] case final message?) {
        controller.jumpTo(message);
      }
      return controller;
    }
    // Forward: the message to forward arrives as route `extra`.
    // `create` runs once per route, so it is sent exactly once,
    // by the controller of the chat the user is now looking at.
    if (draft is ForwardDraft) {
      controller
          .sendForwarded(body: draft.body, type: draft.type)
          .catchError((_) {});
    }
    // Bot deep link: only pre-filled, the user sends it.
    if (draft is ComposerDraft) {
      controller.initialDraft = draft.text;
    }
    // Search result: open scrolled to that message.
    if (draft is JumpToMessage) controller.jumpTo(draft.messageId);
    return controller;
  }

  return ChangeNotifierProvider(
    key: ValueKey(id),
    create: (context) => create(context),
    child: ThreadChatHost(
      conversationId: id,
      uri: uri,
      channel: (threads) => ChatScreen(
        contactId: id,
        spaceChannelTitle: channelTitle,
        spaceReadOnlyMessage: readOnlyMessage,
        spaceDetailsRoute: detailsRoute,
        spaceBotTalkRoute: botTalkRoute,
        showCanvas: showCanvas,
        threadSummaries: threads,
        observeMainRead: true,
        showUnreadThreads:
            uri.queryParameters.containsKey('thread') &&
            !threads.containsKey(uri.queryParameters['thread']),
      ),
      threadBuilder: (thread, close, openRoot) => ChangeNotifierProvider(
        create: (context) => create(context, root: thread.rootId),
        child: ChatScreen(
          contactId: id,
          spaceChannelTitle: channelTitle,
          spaceReadOnlyMessage: readOnlyMessage,
          thread: thread,
          showCanvas: showCanvas,
          closeThread: close,
          openThreadRoot: openRoot,
          focusComposer: uri.queryParameters['compose'] == '1',
        ),
      ),
    ),
  );
}

class _IncomingSpaceInvite extends StatefulWidget {
  const _IncomingSpaceInvite({
    super.key,
    required this.intent,
    required this.id,
  });
  final SpaceInviteIntent intent;
  final String id;

  @override
  State<_IncomingSpaceInvite> createState() => _IncomingSpaceInviteState();
}

class _IncomingSpaceInviteState extends State<_IncomingSpaceInvite> {
  late final _link = widget.intent.take(widget.id);

  @override
  Widget build(BuildContext context) =>
      SpaceJoinScreen(incomingLink: _link, invalid: _link == null);
}

class _SpaceChatRoute extends StatefulWidget {
  const _SpaceChatRoute({
    super.key,
    required this.spaceId,
    required this.groupId,
    this.draft,
    required this.uri,
  });
  final String spaceId;
  final String groupId;
  final Object? draft;
  final Uri uri;

  @override
  State<_SpaceChatRoute> createState() => _SpaceChatRouteState();
}

class _SpaceChatRouteState extends State<_SpaceChatRoute> {
  late final Future<SpaceDetail?> _load;

  @override
  void initState() {
    super.initState();
    final controller = context.read<SpaceController>();
    final id = widget.spaceId;
    _load = Future.microtask(
      () => controller.detail(id) ?? controller.loadDetail(id),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<SpaceController>();
    final l = context.l10n;
    return FutureBuilder(
      future: _load,
      builder: (context, snapshot) {
        final space = controller.detail(widget.spaceId);
        final row = space?.channels
            .where((row) => row.groupId == widget.groupId)
            .firstOrNull;
        final removed = spaceIsRemoved(controller, widget.spaceId);
        final history = context
            .watch<ChatListController?>()
            ?.conversations
            .where((c) => c.id == widget.groupId && c.spaceId == widget.spaceId)
            .firstOrNull;
        if ((!removed && row?.isMember == true) || history != null) {
          final canvas = controller.canvas;
          return _buildChat(
            widget.groupId,
            widget.draft,
            uri: widget.uri,
            channelTitle: row?.isMember == true
                ? channelTitle(l, row!)
                : history?.title ?? l.spaceChannel,
            readOnlyMessage: removed || row?.isMember != true
                ? l.spaceRemoved
                : row!.archived
                ? l.spaceArchived
                : null,
            showCanvas: removed || row?.isMember != true || canvas == null
                ? null
                : (context) => openCanvas(
                    context,
                    spaceId: widget.spaceId,
                    channelId: widget.groupId,
                  ),
            botTalkRoute: removed || row?.isMember != true
                ? null
                : '${spaceChannelPath(widget.spaceId, widget.groupId)}/bot-talk',
            detailsRoute: removed || row?.isMember != true
                ? null
                : '${spaceChannelPath(widget.spaceId, widget.groupId)}/details',
          );
        }
        return Scaffold(
          appBar: AppBar(),
          body: Center(
            child: snapshot.connectionState != ConnectionState.done
                ? const CircularProgressIndicator()
                : Text(l.spaceUnavailable),
          ),
        );
      },
    );
  }
}

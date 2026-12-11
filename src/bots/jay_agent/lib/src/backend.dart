// ---------------------------------------------------------------------------
// backend.dart - what the daemon needs from the bot identity
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2 and 2.3.
//
// [AgentService] holds every rule (tokens, AGENT_ALLOW, run scope, rate
// limit, audit, confirmation, events). An [AgentBackend] only DOES things for
// the bot identity and answers the lookups the rules need (who is in a
// group or space, with which role). The real backend is [BotAgentBackend]
// over calltype_bot; tests can run the same rules over a scripted one.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart' show BotScope;

/// Roles in a space (arch-spaces-channels.md) and in a standalone group.
abstract final class Roles {
  static const owner = 'owner';
  static const admin = 'admin';
  static const member = 'member';

  static bool manages(String? role) => role == owner || role == admin;
}

/// A group (standalone or a space channel) as the rules need it.
class GroupView {
  const GroupView({
    required this.groupId,
    required this.members,
    this.spaceId,
    this.visibility,
    this.business = false,
  });

  final String groupId;

  /// Identity id (lower case) -> group role (`admin`, `member`).
  final Map<String, String> members;
  final String? spaceId;

  /// `open` or `private` for a space channel; null for a standalone group.
  final String? visibility;
  final bool business;

  bool isMember(String identityId) =>
      members.containsKey(identityId.toLowerCase());
}

/// Space settings that change who may do what (A4, A19, canvas rules).
class SpaceRules {
  const SpaceRules({
    this.membersCanCreateChannels = false,
    this.membersCanInvite = false,
    this.canvasEdit = 'admins',
    this.botsEditCanvas = false,
  });

  final bool membersCanCreateChannels;
  final bool membersCanInvite;

  /// `admins` or `members`.
  final String canvasEdit;
  final bool botsEditCanvas;
}

class SpaceView {
  const SpaceView({
    required this.spaceId,
    required this.roles,
    this.bots = const {},
    this.rules = const SpaceRules(),
    this.channels = const {},
  });

  final String spaceId;

  /// Identity id (lower case) -> `owner` / `admin` / `member`.
  final Map<String, String> roles;
  final Set<String> bots;
  final SpaceRules rules;

  /// Channel group id -> visibility.
  final Map<String, String> channels;

  String? roleOf(String identityId) => roles[identityId.toLowerCase()];
  bool isMember(String identityId) => roleOf(identityId) != null;
}

/// One event of section 3.2 as the backend produces it. The daemon assigns
/// the cursor and filters it per token when it is delivered.
class AgentEvent {
  AgentEvent({
    required this.type,
    required this.payload,
    this.conversation,
    this.threadRoot,
    this.spaceId,
    DateTime? at,
  }) : at = (at ?? DateTime.now()).toUtc();

  final String type;
  final String? conversation;
  final String? threadRoot;

  /// For `space` and `member` events of a space (the data rule needs it).
  final String? spaceId;
  final DateTime at;

  /// The type-specific keys (never a sensitive form value).
  final Map<String, Object?> payload;
}

/// How a call reaches the backend.
class InvokeContext {
  const InvokeContext({
    required this.operator,
    this.runId,
    this.initiatorId,
    this.fileBytes,
  });

  /// An operator token (the person who runs the host).
  final bool operator;
  final String? runId;
  final String? initiatorId;

  /// `messages.sendFile`: the bytes the daemon accepted (from the client,
  /// or read by the safe operator path open).
  final Uint8List? fileBytes;
}

/// The bot identity, as the daemon sees it.
abstract interface class AgentBackend {
  /// The bot's identity id (lower case).
  String get selfId;

  /// Performs [method] (already authorized) and returns its result.
  /// Throws [AgentException] for refusals the backend detects itself.
  Future<Object?> invoke(
    String method,
    Map<String, Object?> params,
    InvokeContext context,
  );

  /// The group [groupId] as the bot sees it now; null when it is not a group
  /// the bot can see (then the id may name a 1:1 peer).
  Future<GroupView?> group(String groupId);

  /// The space [spaceId]; null when the bot is not in it.
  Future<SpaceView?> space(String spaceId);

  /// The identity id of [handle], or null.
  Future<String?> identityOfHandle(String handle);

  /// The conversation of [messageId] (history or the bot's own sent
  /// messages), or null when unknown.
  Future<String?> conversationOfMessage(String messageId);

  /// Whether [identityId] is in the bot's contacts (`AGENT_DM=contacts`).
  Future<bool> isContact(String identityId);

  /// The scopes [identityId] holds for the bot in [conversationKey] NOW
  /// (delegation policy); used to re-authorize run tokens and for the
  /// `secrets` rule of sensitive forms.
  Future<Set<BotScope>> scopesOf(String identityId, String conversationKey);

  /// Events: messages, reactions, form answers, thread, space and member
  /// changes.
  Stream<AgentEvent> get events;

  /// Ids of groups whose roster or roles may have changed (the hub's
  /// `GroupChanged` hint, which carries nothing but the id). Not an event
  /// for tokens: the daemon only drops cached memberships and re-checks
  /// every run token (arch-agent-api.md 2.3).
  Stream<String> get groupChanges;
}

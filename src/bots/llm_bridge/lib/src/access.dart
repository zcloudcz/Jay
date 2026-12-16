/// Who the LLM bridge answers (spec 2026-11-09-bot-access A4/A5), as pure
/// logic over a [GroupInfo] so the rules are unit-tested without a hub.
library;

import 'package:calltype_bot/calltype_bot.dart';

import 'public_dm.dart';

/// Env `GROUP_REPLIES`.
enum GroupReplies {
  /// In a group with at least one owner as member, any HUMAN member who
  /// addresses the bot is answered (A4, the default).
  members,

  /// Only owners, also in groups (the behaviour before A4).
  owners;

  static GroupReplies? parse(String raw) => switch (raw.trim().toLowerCase()) {
    'members' => members,
    'owners' => owners,
    _ => null,
  };
}

/// What to do with one incoming message.
sealed class AccessDecision {
  const AccessDecision();
}

/// Answer it; [label] (handle or name) prefixes the turn in groups so the
/// model knows who speaks. Null in 1:1 chats with an owner.
class Answer extends AccessDecision {
  const Answer(this.label);
  final String? label;
}

/// Do not answer, and say nothing.
class Ignore extends AccessDecision {
  const Ignore(this.reason);

  /// For logs and tests.
  final String reason;
}

/// A bot exchange just hit its limit: post the one notice, no answer.
class BotLimitNotice extends AccessDecision {
  const BotLimitNotice();
}

/// Mode `signed` (arch-delegation.md 4.2): an addressed human without
/// `chat`. The glue posts [notAllowedNotice] at most once per sender per
/// hour; no receipt reaction, no turn.
class NotAllowed extends AccessDecision {
  const NotAllowed();
}

/// A stranger in a public 1:1 chat hit a limit (spec 2026-11-27-bot-public-dm
/// P6/P7): post the one notice of this hour, no answer. [daily]: the global
/// daily cap, else the sender's own hourly limit.
class PublicLimitNotice extends AccessDecision {
  const PublicLimitNotice({required this.daily});
  final bool daily;
}

/// The rules. [owners]: owner identity id (lower-case) -> handle.
///
/// WHY humans other than owners only in groups WITH an owner: every answer
/// is paid from the owner's subscription or API key, and the owner sees
/// what the bot says there. A group without him is somebody else's room.
/// The server applies the same group rule (A2) when the bot published its
/// policy; this is the bot's own, independent check.
class LlmAccess {
  LlmAccess({
    required Map<String, String> owners,
    required this.groupReplies,
    required this.botTalk,
    this.publicDm,
  }) : _owners = {for (final e in owners.entries) e.key.toLowerCase(): e.value};

  final Map<String, String> _owners;
  final GroupReplies groupReplies;

  /// Bot-to-bot rules shared with hermes_bridge; built with
  /// [OwnerRule.member] by the glue (A5).
  final BotTalkPolicy botTalk;

  /// `PUBLIC_DM=on` (spec 2026-11-27-bot-public-dm): the limits for
  /// strangers in 1:1; null = off, 1:1 is owners only as before.
  final PublicDmLimiter? publicDm;

  String? ownerHandle(String id) => _owners[id.toLowerCase()];

  /// Cheap pre-decrypt check: owners always.
  bool allowSender(String id) => ownerHandle(id) != null;

  /// Pre-decrypt second chance for a non-owner's 1:1 message (P3): anyone
  /// when public, nobody otherwise. Never asked for group messages, so the
  /// group rules below stay exactly as without the public mode.
  bool allowDirectSender(String id) => publicDm != null;

  /// Whether [senderId] in 1:1 is a stranger of a public bot, i.e. [decide]
  /// needs `directIsBot` (looked up by the caller) and applies the limits.
  bool isPublicStranger(String senderId) =>
      publicDm != null && ownerHandle(senderId) == null;

  /// Pre-decrypt second chance for a non-owner in [group]: a human member
  /// when [groupReplies] allows it and an owner is in the group, or a bot
  /// that the group's bot-talk setting admits. Counting happens later in
  /// [decide], on the authenticated group id.
  bool admitGroupSender(GroupInfo group, String senderId) {
    final member = group.member(senderId);
    if (member == null) return false;
    if (member.isBot) return botTalk.eligible(group, senderId) == null;
    return groupReplies == GroupReplies.members && botTalk.hasOwner(group);
  }

  /// The decision for a message from [senderId]; [group] is null in 1:1.
  /// An allowed bot turn is counted here (call once per message).
  ///
  /// [directIsBot]: whether a 1:1 sender is a bot, from its profile; only
  /// used for strangers of a public bot. Null (unknown) counts as a bot:
  /// the stricter limits and no notice (fail closed).
  AccessDecision decide(
    String senderId,
    GroupInfo? group, {
    bool? directIsBot,
  }) {
    final owner = ownerHandle(senderId);
    if (group == null) {
      if (owner != null) return const Answer(null);
      final limiter = publicDm;
      // WHY no strangers and no bots in 1:1 by default: a private chat has
      // no owner watching it, and a bot-to-bot 1:1 has no human at all.
      // PUBLIC_DM is the owner's explicit choice, bounded by the limits.
      if (limiter == null) return const Ignore('not an owner (1:1)');
      return switch (limiter.check(senderId, isBot: directIsBot ?? true)) {
        PublicVerdict.allow => const Answer(null),
        PublicVerdict.senderLimitNotice => const PublicLimitNotice(
          daily: false,
        ),
        PublicVerdict.dailyLimitNotice => const PublicLimitNotice(daily: true),
        PublicVerdict.drop => const Ignore('public limit reached'),
      };
    }
    if (owner != null) {
      botTalk.humanSpoke(group.groupId);
      return Answer(owner);
    }
    final member = group.member(senderId);
    if (member == null) return const Ignore('not a group member');
    if (member.isBot) {
      return switch (botTalk.checkIncoming(group, senderId)) {
        PeerVerdict.allow => Answer('${_name(member, senderId)} (bot)'),
        PeerVerdict.notify => const BotLimitNotice(),
        PeerVerdict.drop => const Ignore('bot talk not allowed here'),
      };
    }
    if (groupReplies == GroupReplies.owners) {
      return const Ignore('GROUP_REPLIES=owners');
    }
    if (!botTalk.hasOwner(group)) return const Ignore('no owner in the group');
    // A human addressing the bot re-arms bot talk, like an owner does.
    botTalk.humanSpoke(group.groupId);
    return Answer(_name(member, senderId));
  }

  /// The decision in mode `signed`: [scopes] from the delegation policy
  /// replace the owner checks (AC-C2, AC-C11). Bot talk counting and the
  /// public limits stay as in [decide].
  AccessDecision decideSigned(
    String senderId,
    GroupInfo? group,
    ScopeResult scopes, {
    bool? directIsBot,
  }) {
    if (group == null) {
      if (scopes.chat && !scopes.publicOnly) return const Answer(null);
      final limiter = publicDm;
      if (!scopes.publicOnly || limiter == null) return const NotAllowed();
      return switch (limiter.check(senderId, isBot: directIsBot ?? true)) {
        PublicVerdict.allow => const Answer(null),
        PublicVerdict.senderLimitNotice => const PublicLimitNotice(
          daily: false,
        ),
        PublicVerdict.dailyLimitNotice => const PublicLimitNotice(daily: true),
        PublicVerdict.drop => const Ignore('public limit reached'),
      };
    }
    final member = group.member(senderId);
    if (member == null) return const Ignore('not a group member');
    if (member.isBot) {
      // A grant naming the bot gives it `chat`; otherwise bot talk decides
      // exactly as today (4.2).
      if (scopes.chat) return Answer('${_name(member, senderId)} (bot)');
      return switch (botTalk.checkIncoming(group, senderId)) {
        PeerVerdict.allow => Answer('${_name(member, senderId)} (bot)'),
        PeerVerdict.notify => const BotLimitNotice(),
        PeerVerdict.drop => const Ignore('bot talk not allowed here'),
      };
    }
    if (!scopes.chat) return const NotAllowed();
    botTalk.humanSpoke(group.groupId);
    return Answer(
      scopes.root
          ? ownerHandle(senderId) ?? _name(member, senderId)
          : _name(member, senderId),
    );
  }

  static String _name(GroupMember m, String id) =>
      memberLabel(handle: m.handle, displayName: m.displayName, id: id);
}

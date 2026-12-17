// ---------------------------------------------------------------------------
// space_models.dart - what the space screens read (arch-spaces-channels.md
// section 8, ui.md section 3). Plain immutable data, no widgets, no strings:
// a null name means "show the localized placeholder".
// ---------------------------------------------------------------------------

import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:calltype_core/messaging/space_state.dart';

/// Limits the UI shows as capacity (arch-spaces-channels.md 3.4).
const maxSpaceMembers = 100;
const maxChannelDevices = 256;
const maxSpaceChannels = 50;
const maxActiveInvites = 50;

/// One row of the space list (rail / directory).
class SpaceListItem {
  const SpaceListItem({
    required this.spaceId,
    required this.role,
    required this.keyState,
    required this.sortOrder,
    required this.memberCount,
    this.state,
    this.unread = 0,
    this.threadUnread = 0,
    this.rekeyPending = false,
    this.joinedAt,
  });

  final String spaceId;

  /// Verified space state; null = no key yet (placeholder name).
  final SpaceState? state;
  String? get name => state?.name;
  String? get emoji => state?.emoji;
  String get description => state?.description ?? '';

  /// `owner`, `admin` or `member`.
  final String role;
  final SpaceKeyState keyState;

  /// The user's own manual order (0 = never moved: after the moved ones).
  final int sortOrder;
  final int memberCount;

  /// Sum over the channels this device holds; channel and thread unread are
  /// separate so the badge never counts one message twice.
  final int unread;
  final int threadUnread;
  final bool rekeyPending;
  final DateTime? joinedAt;
}

/// One channel of a space, in display order.
class SpaceChannelRow {
  const SpaceChannelRow({
    required this.groupId,
    required this.visibility,
    required this.isMember,
    this.name,
    this.description = '',
    this.category,
    this.archived = false,
    this.isDefault = false,
    this.unread = 0,
    this.threadUnread = 0,
    this.memberCount = 0,
    this.deviceCount = 0,
    this.managers = const [],
    this.botDeviceIds = const [],
    this.rekeyPending = false,
    this.rekeyPendingSince,
  });

  final String groupId;

  /// Decrypted channel name; null = placeholder, always null for a private
  /// channel listed to an owner or admin who is not a member of it.
  final String? name;
  final String description;

  /// `open` or `private`.
  final String visibility;
  bool get isPrivate => visibility == 'private';

  /// Category id of the space state, null = uncategorized.
  final String? category;

  /// Read-only: archived by a manager, or access was lost (history stays).
  final bool archived;
  final bool isMember;
  final bool isDefault;
  final int unread;
  final int threadUnread;
  final int memberCount;
  final int deviceCount;

  /// Identity ids of the channel managers.
  final List<String> managers;
  final List<String> botDeviceIds;
  final bool rekeyPending;
  final DateTime? rekeyPendingSince;
}

/// One member of a space. Every member gets the same rows (AC-A9).
class SpaceMemberRow {
  const SpaceMemberRow({
    required this.identityId,
    required this.role,
    required this.userHandle,
    this.displayName,
    this.profileName,
    this.isBot = false,
    this.joinedAt,
    this.isSelf = false,
  });

  final String identityId;
  final String role;
  final String userHandle;

  /// The name to SHOW (MemberNames rule, spec
  /// 2026-12-17-any-device-management C3): the viewer's own name for the
  /// contact, else the member's profile name; null = show [userHandle].
  final String? displayName;

  /// The profile name the member published, only when [displayName] is the
  /// viewer's own name and differs from it (for a subtitle); else null.
  final String? profileName;
  final bool isBot;
  final DateTime? joinedAt;
  final bool isSelf;
}

/// Members of one channel and who can still be added to it (spec
/// 2026-12-15-mentions-and-channel-members section 5).
class SpaceChannelRoster {
  const SpaceChannelRoster({
    required this.channel,
    required this.members,
    required this.addablePeople,
    required this.addableBots,
    required this.canManage,
    required this.membersKnown,
    this.readOnlyReason,
  });

  /// [memberIds]: identity ids from `GET /groups/{id}/members`, or null
  /// when this identity may not read them (see [membersKnown]).
  factory SpaceChannelRoster.of(
    SpaceDetail detail,
    SpaceChannelRow channel,
    Set<String>? memberIds,
  ) {
    final all = [...detail.people, ...detail.bots];
    final self = all.where((m) => m.isSelf).firstOrNull;
    final known = memberIds != null;
    // WHY the listing's bots count only without a member list: the list
    // is read live, the listing may be older. A bot removed since would
    // otherwise stay shown and could not be added again. Without the list
    // (a manager outside a private channel) the listing is all we have.
    final inChannel = memberIds ?? channel.botDeviceIds.toSet();
    final manager =
        detail.isAdmin || channel.managers.contains(self?.identityId);
    final active = !channel.archived;
    return SpaceChannelRoster(
      channel: channel,
      members: [
        for (final m in all)
          if (inChannel.contains(m.identityId)) m,
      ],
      // A person is never ADDED to an open channel: every person of the
      // space is in it by derivation (server: 409 `open_channel`).
      addablePeople: [
        if (active && channel.isPrivate)
          for (final m in detail.people)
            if (!inChannel.contains(m.identityId) && !m.isSelf) m,
      ],
      addableBots: [
        if (active)
          for (final m in detail.bots)
            if (!inChannel.contains(m.identityId) && !m.isSelf) m,
      ],
      // By identity (1.5.0): every linked device of a manager manages.
      canManage: manager,
      membersKnown: known,
      readOnlyReason: manager ? detail.readOnlyReason : null,
    );
  }

  final SpaceChannelRow channel;

  /// People and bots in the channel, in the space roster's order.
  final List<SpaceMemberRow> members;

  /// Space people who can be added: empty for an open channel.
  final List<SpaceMemberRow> addablePeople;

  /// Space bots that are not in the channel yet (any visibility).
  final List<SpaceMemberRow> addableBots;

  /// This identity may add and remove (from any of its devices): a channel
  /// manager, the owner or an admin.
  final bool canManage;

  /// False when the member list could not be read (an owner or admin who
  /// is not in this private channel, or offline).
  final bool membersKnown;

  /// Set when the role would allow managing but this device may not.
  final SpaceReadOnlyReason? readOnlyReason;

  /// Whether [member] may be removed here: a bot from any channel, a
  /// person only from a private one; never the viewer itself (leaving is
  /// its own action).
  bool canRemove(SpaceMemberRow member) =>
      canManage && !member.isSelf && (member.isBot || channel.isPrivate);
}

/// Capacity for the hints at create, join, add, channel create and invite.
class SpaceCapacity {
  const SpaceCapacity({
    required this.members,
    required this.devices,
    required this.channels,
  });

  final int members;
  final int devices;

  /// Unarchived channels.
  final int channels;
  int get maxMembers => maxSpaceMembers;
  int get maxDevices => maxChannelDevices;
  int get maxChannels => maxSpaceChannels;
  int get membersLeft => (maxMembers - members).clamp(0, maxMembers);
  int get channelsLeft => (maxChannels - channels).clamp(0, maxChannels);
}

/// Why management is read only here (ui.md "Do this on your primary
/// device"); null = this device may manage per role.
enum SpaceReadOnlyReason { companion }

/// Everything one space screen shows.
class SpaceDetail {
  const SpaceDetail({
    required this.spaceId,
    required this.role,
    required this.keyState,
    required this.settings,
    required this.channels,
    required this.people,
    required this.bots,
    required this.capacity,
    required this.isCompanion,
    required this.fresh,
    this.state,
    this.defaultChannelId,
    this.joinedAt,
    this.rekeyPending = false,
    this.rekeyPendingSince,
  });

  final String spaceId;
  final SpaceState? state;
  final String role;
  final SpaceKeyState keyState;
  final SpaceSettings settings;
  final String? defaultChannelId;

  /// Categories of the space state, in order (channels name them by id).
  List<SpaceCategory> get categories => state?.categories ?? const [];

  /// Channels in display order (5.2 `arrange`).
  final List<SpaceChannelRow> channels;
  final List<SpaceMemberRow> people;
  final List<SpaceMemberRow> bots;

  /// The own membership start: earlier messages do not exist here.
  final DateTime? joinedAt;
  final bool rekeyPending;
  final DateTime? rekeyPendingSince;
  final SpaceCapacity capacity;
  final bool isCompanion;

  /// False when the server could not be asked (offline): cached rows only,
  /// private channels the user is not a member of are missing.
  final bool fresh;

  bool get isAdmin => role == 'owner' || role == 'admin';

  /// Always null since 1.5.0 (spec 2026-12-17-any-device-management C1):
  /// management is decided by the identity's role on every linked device.
  /// Kept, like [isCompanion], until the screens stop reading it.
  SpaceReadOnlyReason? get readOnlyReason => null;
  bool get canManage => isAdmin;
  bool get canCreateChannel => isAdmin || settings.membersCanCreateChannels;
  bool get canInvite => isAdmin || settings.membersCanInvite;
}

/// One invite of the invite list.
class SpaceInviteRow {
  const SpaceInviteRow({
    required this.inviteId,
    required this.createdBy,
    required this.uses,
    required this.allowBots,
    required this.revoked,
    required this.stale,
    required this.hasSecret,
    this.createdAt,
    this.expiresAt,
    this.maxUses,
    this.link,
    this.now,
  });

  final String inviteId;
  final String createdBy;
  final DateTime? createdAt;
  final DateTime? expiresAt;
  final int? maxUses;
  final int uses;
  final bool allowBots;
  final bool revoked;

  /// Paused after a rotation until its creator's primary re-wraps it.
  final bool stale;

  /// THIS device created it and still holds the link secret.
  final bool hasSecret;

  /// The link, only when [hasSecret].
  final String? link;
  final DateTime? now;

  bool get expired =>
      expiresAt != null && !expiresAt!.isAfter(now ?? DateTime.now());
  bool get usedUp => maxUses != null && uses >= maxUses!;

  /// Could somebody join with it right now.
  bool get usable => !revoked && !stale && !expired && !usedUp;

  /// Copy, Share and QR are offered only for this (ui.md).
  bool get canShare => hasSecret && usable;
}

/// What the join screen shows before joining (A16 preview).
class SpaceJoinPreviewData {
  const SpaceJoinPreviewData({
    required this.spaceId,
    required this.memberCount,
    required this.inviterId,
    this.state,
    this.inviterName,
    this.alreadyMember = false,
  });

  final String spaceId;
  final SpaceState? state;
  String? get name => state?.name;
  String? get emoji => state?.emoji;
  String get description => state?.description ?? '';
  final int memberCount;
  int get membersLeft =>
      (maxSpaceMembers - memberCount).clamp(0, maxSpaceMembers);
  final String inviterId;

  /// The inviter's contact name on this device; null = unknown person.
  final String? inviterName;
  final bool alreadyMember;
}

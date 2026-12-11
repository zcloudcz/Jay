// ---------------------------------------------------------------------------
// rules.dart - who may perform a management action (min(bot, initiator))
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2.3 ("Management ... Allowed when the bot may
// do it AND the initiator could do the same action in the app") and the
// role rules of arch-spaces-channels.md (A4-A19) and the canvas rules of
// arch-canvas-search-ask.md.
//
// WHY a client-side copy of the server's rules: the SERVER only knows the
// bot made the call, so it checks the bot's rights. The person who started
// the turn is invisible to it; without this check a member could make the
// bot use an admin right the member does not have. The same function runs
// for the bot (so a refusal is explained before a request is sent) and for
// the initiator.
// ---------------------------------------------------------------------------

import 'backend.dart';

/// The context of one management call.
class ManageTarget {
  const ManageTarget({
    this.space,
    this.group,
    this.scopeIsSpace = false,
    this.subjectId,
    this.params = const {},
  });

  /// The space the call is about (also the space of a channel).
  final SpaceView? space;

  /// The group or channel the call is about.
  final GroupView? group;

  /// `canvas.set` on the space canvas (not a channel canvas).
  final bool scopeIsSpace;

  /// The identity the call acts ON (the `handle` of a member removal or a
  /// role change), lower case; null when there is none or it is unknown.
  final String? subjectId;

  /// The request params: some rules depend on them (an invite without
  /// expiry is an owner and admin decision).
  final Map<String, Object?> params;
}

/// Whether [identityId] could perform [method] on [target] in the app.
/// [isBot] applies the bot limits (a bot edits a canvas only when the space
/// allows bots to, unless it manages the space).
bool mayManage(
  String method,
  String identityId, {
  required ManageTarget target,
  bool isBot = false,
}) {
  final id = identityId.toLowerCase();
  final space = target.space;
  final group = target.group;
  final spaceRole = space?.roleOf(id);
  final managesSpace = Roles.manages(spaceRole);
  final groupAdmin = group?.members[id] == Roles.admin;
  final rules = space?.rules ?? const SpaceRules();
  final subject = target.subjectId;
  final subjectRole = subject == null ? null : space?.roleOf(subject);
  switch (method) {
    // Actions on one's own identity, or that create something new.
    case 'identity.setName':
    case 'contacts.add':
    case 'contacts.remove':
    case 'spaces.create':
    case 'groups.create':
    case 'spaces.join':
    case 'bot.setCommands':
    case 'bot.setRunOptions':
      return true;
    case 'spaces.leave':
      return spaceRole != null;
    case 'spaces.delete':
    case 'spaces.transferOwnership':
      return spaceRole == Roles.owner;
    case 'spaces.members.setRole':
      // The server answers owner_must_transfer for the owner's own row; a
      // role change of the owner is a transfer, never this method.
      return spaceRole == Roles.owner && subjectRole != Roles.owner;
    case 'spaces.members.remove':
      // Server A7: the owner removes anyone but the owner; an admin removes
      // plain members only, never the owner or another admin. Checked for
      // the initiator too, or an admin could make an owner bot remove a
      // fellow admin.
      if (spaceRole == Roles.owner) return subjectRole != Roles.owner;
      return spaceRole == Roles.admin &&
          subjectRole != Roles.owner &&
          subjectRole != Roles.admin;
    case 'spaces.update':
    case 'spaces.setDefaultChannel':
    case 'spaces.invites.list':
    case 'spaces.invites.revoke':
    case 'channels.update':
    case 'channels.delete':
      return managesSpace;
    case 'channels.setVisibility':
      // Server A17: a visibility change is a key change, so only a channel
      // manager who is a MEMBER of the channel may start it (a space admin
      // outside a private channel manages its members but cannot read it).
      // Space role alone must not be enough here: an outside admin could
      // otherwise make a bot that manages the channel open it and disclose
      // its sealed state and canvas to the whole space.
      return group != null && group.isMember(id) && groupAdmin;
    case 'spaces.members.add':
      // A6: a direct addition is owner or admin only; membersCanInvite
      // lets a member create an invite link, not add someone.
      return managesSpace;
    case 'spaces.invites.create':
      if (managesSpace) return true;
      // Server A14: a human member with membersCanInvite, never a bot
      // member, and only with an expiry ("no expiry" is an owner and admin
      // decision).
      return spaceRole != null &&
          rules.membersCanInvite &&
          !isBot &&
          target.params['expiresInHours'] != null;
    case 'channels.create':
      return managesSpace ||
          (spaceRole != null && rules.membersCanCreateChannels);
    case 'channels.members.add':
    case 'channels.members.remove':
      if (space != null) {
        return managesSpace || (groupAdmin && group?.isMember(id) == true);
      }
      return groupAdmin;
    case 'groups.leave':
      return group?.isMember(id) ?? false;
    case 'topic.set':
      return groupAdmin || (group?.spaceId != null && managesSpace);
    case 'canvas.set':
      if (space == null || spaceRole == null) return false;
      if (!target.scopeIsSpace && group != null && !group.isMember(id)) {
        return false;
      }
      if (managesSpace) return true;
      if (isBot && !rules.botsEditCanvas) return false;
      // `admins` includes the managers of a channel for the canvas of that
      // channel (a manager is the admin of its channel; AC-F4, server A19).
      // A bot is judged as a bot above, and the space canvas has no manager.
      if (!isBot && !target.scopeIsSpace && groupAdmin) return true;
      return rules.canvasEdit == 'members';
  }
  // A method without a rule here is refused: new management methods must
  // add one (methods_test checks every class-m method is covered).
  return false;
}

/// The class-m methods [mayManage] knows (for the completeness test).
const managedMethods = {
  'identity.setName',
  'contacts.add',
  'contacts.remove',
  'spaces.create',
  'groups.create',
  'spaces.join',
  'bot.setCommands',
  'bot.setRunOptions',
  'spaces.leave',
  'spaces.delete',
  'spaces.transferOwnership',
  'spaces.members.setRole',
  'spaces.update',
  'spaces.setDefaultChannel',
  'spaces.members.remove',
  'spaces.invites.list',
  'spaces.invites.revoke',
  'channels.update',
  'channels.setVisibility',
  'channels.delete',
  'spaces.members.add',
  'spaces.invites.create',
  'channels.create',
  'channels.members.add',
  'channels.members.remove',
  'groups.leave',
  'topic.set',
  'canvas.set',
};

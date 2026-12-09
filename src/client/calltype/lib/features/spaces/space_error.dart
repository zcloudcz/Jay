// ---------------------------------------------------------------------------
// space_error.dart - every refusal of a space action as one enum
// ---------------------------------------------------------------------------
// Contract: arch-spaces-channels.md section 8 ("error codes above as enum
// SpaceError (one generic value for every unusable invite)") and ui.md
// section 3 (which codes get concrete guidance). The UI (S11) maps each
// value to a localized text; no string lives here.
// ---------------------------------------------------------------------------

import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:dio/dio.dart';

/// Why a space action did not happen.
enum SpaceError {
  /// The text is not a Jay invite link at all (kept apart from
  /// [inviteUnusable], ui.md "Separate a malformed link").
  invalidLink,

  /// Wrong token, revoked, expired, used up or stale: the server answers all
  /// of them with one 404 on purpose (AC-A14), so the app shows one state.
  inviteUnusable,

  /// The space has 100 members (`space_full`).
  spaceFull,

  /// A channel would exceed 256 devices (`space_device_limit`, also the
  /// hub's last-line `fanout_too_many_devices`).
  deviceLimit,

  /// The invite does not admit bots (`bots_not_allowed`).
  botsNotAllowed,

  /// A business identity may only join business spaces
  /// (`business_conversation_required`, `business_group`).
  businessConversationRequired,

  /// 20 owned or 50 joined spaces (`space_limit`).
  spaceLimit,

  /// 50 unarchived channels (`channel_limit`).
  channelLimit,

  /// 50 active invites (`invite_limit`).
  inviteLimit,

  /// A removal is waiting for its key rotation: blob writes and new invites
  /// of the scope wait (`rekey_pending`, `rekey_in_progress`).
  rekeyPending,

  /// This device is a companion: management happens on the primary
  /// (`companion_cannot_manage_groups`, also refused locally before any
  /// request).
  companion,

  /// The role does not allow it (`not_allowed`, any other 403).
  notAllowed,

  /// A sole owner must transfer ownership before leaving.
  ownerMustTransfer,

  /// Bots cannot be admins.
  botCannotBeAdmin,

  /// Membership of an open channel follows the space (`open_channel`).
  openChannel,

  /// Channel roles are derived from the space (`derived_role`).
  derivedRole,

  /// The default channel cannot be archived or deleted.
  defaultChannel,

  /// Moving a group: some members are not in the space yet.
  membersNotInSpace,

  /// Moving a group: some member rows name a companion device.
  nonPrimaryMembers,

  /// The target is already a member / already in a space.
  alreadyMember,

  /// The space, channel, member or blob no longer exists for this identity.
  notFound,

  /// This device has no verified key of the scope yet (keys arrive from
  /// another member; the UI offers "Retry sync").
  missingKey,

  /// A key or an invite grant did not verify (tampered link or server).
  keyUnverified,

  /// Concurrent edits did not settle after the retries.
  conflict,

  /// The edit itself is invalid (name length, too many categories, ...).
  invalidInput,

  /// 429: try again later; [SpaceFailure.retryAfter] when the server said.
  rateLimited,

  /// No connection to the server.
  offline,

  /// The server has no spaces at all (`GET /spaces` answers 404): spaces are
  /// hidden, Home works as today.
  unsupported,

  /// Anything else.
  unknown,
}

/// A space action that did not happen, with what the UI needs to explain it.
class SpaceFailure implements Exception {
  const SpaceFailure(this.error, {this.code, this.retryAfter, this.count});

  final SpaceError error;

  /// The raw server or service code, for diagnostics only (never shown).
  final String? code;

  /// Server hint for [SpaceError.rateLimited].
  final Duration? retryAfter;

  /// How many members block a move (`members_not_in_space`,
  /// `non_primary_members`), when the server said.
  final int? count;

  @override
  String toString() => 'SpaceFailure($error, $code)';
}

/// Server and service codes -> [SpaceError]. Codes not listed fall back by
/// HTTP status in [spaceFailureOf].
const _codes = <String, SpaceError>{
  'invalid_link': SpaceError.invalidLink,
  'invite_not_found': SpaceError.inviteUnusable,
  'invalid_invite': SpaceError.inviteUnusable,
  'space_full': SpaceError.spaceFull,
  'space_device_limit': SpaceError.deviceLimit,
  'fanout_too_many_devices': SpaceError.deviceLimit,
  'bots_not_allowed': SpaceError.botsNotAllowed,
  'business_conversation_required': SpaceError.businessConversationRequired,
  'business_group': SpaceError.businessConversationRequired,
  'space_limit': SpaceError.spaceLimit,
  'channel_limit': SpaceError.channelLimit,
  'invite_limit': SpaceError.inviteLimit,
  'rekey_pending': SpaceError.rekeyPending,
  'rekey_in_progress': SpaceError.rekeyPending,
  'companion_cannot_manage_groups': SpaceError.companion,
  'not_allowed': SpaceError.notAllowed,
  'owner_must_transfer': SpaceError.ownerMustTransfer,
  'bot_cannot_be_admin': SpaceError.botCannotBeAdmin,
  'open_channel': SpaceError.openChannel,
  'derived_role': SpaceError.derivedRole,
  'default_channel': SpaceError.defaultChannel,
  'members_not_in_space': SpaceError.membersNotInSpace,
  'non_primary_members': SpaceError.nonPrimaryMembers,
  'already_member': SpaceError.alreadyMember,
  'already_in_space': SpaceError.alreadyMember,
  'space_not_found': SpaceError.notFound,
  'channel_not_found': SpaceError.notFound,
  'group_not_found': SpaceError.notFound,
  'not_a_member': SpaceError.notFound,
  'not_a_space_member': SpaceError.notFound,
  'device_not_found': SpaceError.notFound,
  'no_blob': SpaceError.notFound,
  'missing_key': SpaceError.missingKey,
  'key_unverified': SpaceError.keyUnverified,
  'invalid_key': SpaceError.keyUnverified,
  'conflict': SpaceError.conflict,
  'version_conflict': SpaceError.conflict,
  'membership_changed': SpaceError.conflict,
  'stale_key_epoch': SpaceError.conflict,
  'invalid_state': SpaceError.invalidInput,
  'invalid_request': SpaceError.invalidInput,
  'invalid_setting': SpaceError.invalidInput,
  'invalid_role': SpaceError.invalidInput,
  'invalid_visibility': SpaceError.invalidInput,
  'blob_too_large': SpaceError.invalidInput,
  'offline': SpaceError.offline,
};

/// The [SpaceFailure] for anything a space action threw.
SpaceFailure spaceFailureOf(Object error) {
  if (error is SpaceFailure) return error;
  if (error is SpaceServiceException) {
    final cause = error.cause;
    // The service wraps API refusals; the API exception has the status and
    // the body (retry hint, counts).
    if (cause is SpaceApiException) return _fromApi(cause);
    return _fromCode(error.code, status: null);
  }
  if (error is SpaceApiException) return _fromApi(error);
  if (error is DioException) {
    final status = error.response?.statusCode;
    if (status == null) return const SpaceFailure(SpaceError.offline);
    final data = error.response?.data;
    final code = data is Map ? (data['code'] ?? data['error']) : null;
    return _fromCode(code is String ? code : '', status: status);
  }
  return const SpaceFailure(SpaceError.unknown);
}

SpaceFailure _fromApi(SpaceApiException e) {
  if (e.isOffline) return const SpaceFailure(SpaceError.offline);
  final failure = _fromCode(e.code, status: e.status);
  final retry = e.body['retryAfter'];
  final count = e.body['count'];
  return SpaceFailure(
    failure.error,
    code: e.code,
    retryAfter: retry is int ? Duration(seconds: retry) : null,
    count: count is int ? count : null,
  );
}

SpaceFailure _fromCode(String code, {required int? status}) {
  final known = _codes[code];
  if (known != null) return SpaceFailure(known, code: code);
  final byStatus = switch (status) {
    429 => SpaceError.rateLimited,
    403 => SpaceError.notAllowed,
    404 => SpaceError.notFound,
    409 => SpaceError.conflict,
    400 || 413 => SpaceError.invalidInput,
    _ => SpaceError.unknown,
  };
  return SpaceFailure(byStatus, code: code.isEmpty ? null : code);
}

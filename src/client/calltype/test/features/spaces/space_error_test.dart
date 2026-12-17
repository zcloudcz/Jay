// SpaceError mapping (package S09, arch-spaces-channels.md section 8): one
// generic value for every unusable invite, a malformed link apart, and the
// codes ui.md gives concrete guidance for.

import 'package:calltype/features/spaces/space_error.dart';
import 'package:calltype/features/spaces/space_ui.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';

void main() {
  test('an old server refusing a linked device shows unavailable', () {
    expect(
      spaceErrorText(
        l10nEn,
        SpaceApiException(403, 'companion_cannot_manage_groups'),
      ),
      l10nEn.spaceUnavailable,
    );
  });

  SpaceError api(int status, String code) =>
      spaceFailureOf(SpaceApiException(status, code)).error;

  test('server codes map to their guidance', () {
    const table = {
      'invite_not_found': SpaceError.inviteUnusable,
      'space_full': SpaceError.spaceFull,
      'space_device_limit': SpaceError.deviceLimit,
      'fanout_too_many_devices': SpaceError.deviceLimit,
      'bots_not_allowed': SpaceError.botsNotAllowed,
      'business_conversation_required': SpaceError.businessConversationRequired,
      'space_limit': SpaceError.spaceLimit,
      'channel_limit': SpaceError.channelLimit,
      'invite_limit': SpaceError.inviteLimit,
      'rekey_pending': SpaceError.rekeyPending,
      'companion_cannot_manage_groups': SpaceError.companion,
      'owner_must_transfer': SpaceError.ownerMustTransfer,
      'bot_cannot_be_admin': SpaceError.botCannotBeAdmin,
      'open_channel': SpaceError.openChannel,
      'derived_role': SpaceError.derivedRole,
      'members_not_in_space': SpaceError.membersNotInSpace,
      'non_primary_members': SpaceError.nonPrimaryMembers,
      'version_conflict': SpaceError.conflict,
    };
    for (final e in table.entries) {
      expect(api(409, e.key), e.value, reason: e.key);
    }
  });

  test('unknown codes fall back by status; offline is its own value', () {
    expect(api(429, ''), SpaceError.rateLimited);
    expect(api(403, 'whatever'), SpaceError.notAllowed);
    expect(api(404, ''), SpaceError.notFound);
    expect(api(500, ''), SpaceError.unknown);
    expect(api(0, 'offline'), SpaceError.offline);
  });

  test('service codes, wrapped API refusals, hints and other errors', () {
    expect(
      spaceFailureOf(const SpaceServiceException('invalid_link')).error,
      SpaceError.invalidLink,
    );
    expect(
      spaceFailureOf(const SpaceServiceException('missing_key')).error,
      SpaceError.missingKey,
    );
    final wrapped = spaceFailureOf(
      const SpaceServiceException(
        'space_full',
        SpaceApiException(409, 'members_not_in_space', {'count': 3}),
      ),
    );
    expect(wrapped.error, SpaceError.membersNotInSpace);
    expect(wrapped.count, 3);
    final limited = spaceFailureOf(
      const SpaceApiException(429, 'rate_limited', {'retryAfter': 30}),
    );
    expect(limited.error, SpaceError.rateLimited);
    expect(limited.retryAfter, const Duration(seconds: 30));
    final options = RequestOptions(path: '/x');
    expect(
      spaceFailureOf(DioException(requestOptions: options)).error,
      SpaceError.offline,
    );
    expect(spaceFailureOf(StateError('x')).error, SpaceError.unknown);
    const failure = SpaceFailure(SpaceError.companion);
    expect(identical(spaceFailureOf(failure), failure), isTrue);
  });
}

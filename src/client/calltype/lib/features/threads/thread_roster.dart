// ---------------------------------------------------------------------------
// thread_roster.dart - who is a group admin, for thread event authority
// (arch-threads.md section 2, "Authority")
// ---------------------------------------------------------------------------
// The receiver uses its cached roster only when it was fetched less than 60
// seconds ago and no GroupChanged / SpaceChanged (reason `members`) arrived
// since; otherwise it refetches before it decides, for a positive answer as
// much as for a negative one. WHY refetch for a positive answer too: a
// demoted admin's rename must not be accepted from a stale "admin" entry.
// ---------------------------------------------------------------------------

import 'dart:async';

import 'package:calltype_core/network/api_client.dart';

/// How long a fetched roster may be used without asking the server again.
const threadRosterMaxAge = Duration(seconds: 60);

/// Admin lookups per group, with the freshness rule above.
class ThreadRoster {
  ThreadRoster({
    required Future<List<GroupMemberInfo>> Function(String groupId) fetch,
    Stream<Map<String, dynamic>>? groupChanged,
    Stream<Map<String, dynamic>>? spaceChanged,
    DateTime Function()? clock,
  }) : _fetch = fetch,
       _clock = clock ?? DateTime.now {
    _subscriptions = [
      if (groupChanged != null) groupChanged.listen((_) => invalidateAll()),
      if (spaceChanged != null)
        spaceChanged.listen((event) {
          // Only a membership change can change a role.
          final reason = event['reason'];
          if (reason == null || reason == 'members') invalidateAll();
        }),
    ];
  }

  /// The roster from [api] (`GET /groups/{id}/members`).
  factory ThreadRoster.fromApi(
    ApiClient api, {
    Stream<Map<String, dynamic>>? groupChanged,
    Stream<Map<String, dynamic>>? spaceChanged,
    DateTime Function()? clock,
  }) => ThreadRoster(
    fetch: api.getGroupMemberInfos,
    groupChanged: groupChanged,
    spaceChanged: spaceChanged,
    clock: clock,
  );

  final Future<List<GroupMemberInfo>> Function(String groupId) _fetch;
  final DateTime Function() _clock;
  late final List<StreamSubscription<Map<String, dynamic>>> _subscriptions;
  final _cache = <String, (DateTime, Map<String, String>)>{};

  /// Number of server fetches (tests pin the freshness rule with it).
  int fetches = 0;

  /// Forgets every cached roster (a `GroupChanged` or `SpaceChanged`
  /// `members` event; the event does not always name the group).
  void invalidateAll() => _cache.clear();

  /// The role of [identityId] in [groupId] (`admin`, `member`, ...), null
  /// when not a member. Throws when the roster cannot be fetched: the
  /// caller's message then stays queued and is decided later.
  Future<String?> roleOf(String groupId, String identityId) async {
    final key = groupId.toLowerCase();
    final cached = _cache[key];
    final now = _clock();
    Map<String, String> roles;
    if (cached != null && now.difference(cached.$1) < threadRosterMaxAge) {
      roles = cached.$2;
    } else {
      fetches++;
      final members = await _fetch(groupId);
      roles = {for (final m in members) m.deviceId.toLowerCase(): m.role};
      _cache[key] = (now, roles);
    }
    return roles[identityId.toLowerCase()];
  }

  Future<bool> isAdmin(String groupId, String identityId) async =>
      await roleOf(groupId, identityId) == 'admin';

  void dispose() {
    for (final s in _subscriptions) {
      unawaited(s.cancel());
    }
  }
}

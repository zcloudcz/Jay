import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/user_safety_api.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart';
import 'profile_groups.dart';
import 'profile_types.dart';

/// The union is identity-based, so removing a contact does not exclude someone
/// who still shares a group or space. Blocks and bots always win.
Set<String> profileAudience({
  required Iterable<String> contacts,
  required Iterable<String> groupMembers,
  required Iterable<String> spaceMembers,
  required Set<String> blocked,
  required Set<String> bots,
  required String self,
}) => {...contacts, ...groupMembers, ...spaceMembers}
    .where(
      (id) =>
          ProfileCipher.validId(id) &&
          id != self &&
          !blocked.contains(id) &&
          !bots.contains(id),
    )
    .toSet();

class CurrentProfileAudience {
  CurrentProfileAudience(this.db, this.api, this.directory);
  final AppDatabase db;
  final ApiClient api;
  final DeviceDirectory Function() directory;

  /// No fallback to a stale roster on network failure: that could send a fresh
  /// key to someone who has left. A failed pass does not update the audience
  /// baseline or perform removal rotation.
  Future<Set<String>> load() async {
    final dir = directory();
    final contacts = <String>{};
    final groups = <String>{};
    final spaces = <String>{};
    final bots = <String>{};
    for (final c in await db.select(db.contacts).get()) {
      final id = await dir.identityOf(c.deviceId);
      contacts.add(id);
      if (c.isBot) bots.add(id);
    }
    for (final c in await db.select(db.conversations).get()) {
      if (c.type == 'group' && c.spaceId == null) {
        await rememberProfileGroup(db, c.id);
      }
    }
    // A cold start/reconnect may have missed every membership notification.
    // These IDs are discovery only; the live roster below still grants access.
    for (final id in await api.getGroupIds()) {
      await rememberProfileGroup(db, id);
    }
    final known = await (db.select(
      db.backupState,
    )..where((s) => s.key.like('$profileGroupPrefix%'))).get();
    for (final row in known) {
      final groupId = row.key.substring(profileGroupPrefix.length);
      Future<void> forget() =>
          (db.delete(db.backupState)..where((s) => s.key.equals(row.key))).go();
      try {
        final members = await api.getGroupMemberInfos(groupId);
        final ids = <String>{};
        for (final m in members) {
          final id = await dir.identityOf(m.deviceId);
          ids.add(id);
          if (m.isBot || m.role == 'auditor') bots.add(id);
        }
        if (ids.contains(dir.selfIdentityId)) {
          groups.addAll(ids);
        } else {
          await forget();
        }
      } on DioException catch (e) {
        if (e.response?.statusCode != 403 && e.response?.statusCode != 404) {
          rethrow;
        }
        await forget();
      }
    }
    for (final summary in await api.spaces.listSpaces()) {
      final space = await api.spaces.getSpace(summary.spaceId);
      if (!space.members.any((m) => m.deviceId == dir.selfIdentityId)) continue;
      for (final m in space.members) {
        spaces.add(m.deviceId);
        if (m.isBot) bots.add(m.deviceId);
      }
    }
    final blocked = {
      for (final user in await api.getBlockedUsers())
        user.deviceId.toLowerCase(),
    };
    for (final row in await db.select(db.backupState).get()) {
      if (row.key.startsWith('block:')) blocked.add(row.key.substring(6));
    }
    final candidates = profileAudience(
      contacts: contacts,
      groupMembers: groups,
      spaceMembers: spaces,
      blocked: blocked,
      bots: bots,
      self: dir.selfIdentityId,
    );
    // Contacts and live membership responses already include the immutable
    // bot flag. Do not repeat a metadata request for every group member.
    return candidates;
  }
}

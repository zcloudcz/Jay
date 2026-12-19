import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/group_dtos.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart';

/// What the server says about a group this device may not know yet.
typedef KnownGroup = ({GroupDetails details, String? spaceId});

/// Makes sure an ordinary group this identity is a member of has its local
/// conversation row, and returns what the server knows about it; null when
/// the server does not confirm the membership (not a member, no such
/// group, a 1:1 id, offline).
///
/// WHY: the row of a group is created by its first message. A group call
/// stores no message, so in a group created a moment ago the ring, the
/// call alert of an offline member and the chat behind the call screen
/// had nothing to open. Membership comes from `GET /groups/{id}`, which
/// answers only to a member identity.
///
/// A channel of a space gets no row here (channels open without one, from
/// the space details; [KnownGroup.spaceId] says which space), and neither
/// does a business group (its row carries the organization, set by the
/// business flow).
Future<KnownGroup?> ensureGroupConversation(
  AppDatabase db,
  ApiClient api,
  String groupId,
) async {
  final GroupDetails details;
  try {
    details = await api.getGroup(groupId);
  } catch (_) {
    return null;
  }
  final space = details.raw['space'];
  final spaceId = space is Map ? space['spaceId'] : null;
  if (spaceId is String) return (details: details, spaceId: spaceId);
  if (details.raw['organizationId'] == null) {
    // The inbox may be saving the first message at this very moment: its
    // row wins.
    await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            id: groupId,
            type: 'group',
            // Sorted like a group that just got its first message.
            lastMessageAt: Value(DateTime.now()),
          ),
          mode: InsertMode.insertOrIgnore,
        );
  }
  return (details: details, spaceId: null);
}

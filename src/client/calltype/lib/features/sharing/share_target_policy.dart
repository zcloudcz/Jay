import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/user_safety_api.dart';
import 'package:calltype_core/spaces/space_service.dart' show SpaceKeyState;
import 'package:calltype_core/spaces/space_api.dart' show SpaceApiException;
import 'package:calltype_core/storage/database.dart';
import 'package:dio/dio.dart';

import '../chat/chat_controller.dart';
import '../spaces/space_controller.dart';
import '../spaces/space_models.dart';

/// Live policy for the explicit share send, not a chooser snapshot. The normal
/// sender/server remain authoritative; failures here never enqueue new rows.
class ShareTargetPolicy {
  ShareTargetPolicy({
    required this.database,
    required this.api,
    required this.directory,
    required this.isBlocked,
    required this.loadSpace,
  });

  factory ShareTargetPolicy.forSession({
    required AppDatabase database,
    required ApiClient api,
    required DeviceDirectory Function() directory,
    required bool Function(String) isBlocked,
    required SpaceController spaces,
  }) => ShareTargetPolicy(
    database: database,
    api: api,
    directory: directory,
    isBlocked: isBlocked,
    loadSpace: spaces.loadDetailForPermission,
  );

  final AppDatabase database;
  final ApiClient api;
  final DeviceDirectory Function() directory;
  final bool Function(String) isBlocked;
  final Future<SpaceDetail?> Function(String) loadSpace;

  Future<bool> canSend(ChatController chat) async {
    if (chat.threadRootId != null ||
        chat.myIdentityId != directory().selfIdentityId) {
      return false;
    }
    return allows(chat.conversationId);
  }

  /// One block list and one refresh per space for a single chooser scan.
  /// Explicit send still uses uncached allows() for every policy check.
  Future<bool> Function(String) chooserCheck(void Function() check) {
    Future<List<BlockedUser>>? blocks;
    final spaces = <String, Future<SpaceDetail?>>{};
    return (id) => _allows(
      id,
      check,
      () => blocks ??= api.getBlockedUsers().catchError((Object error) {
        blocks = null;
        throw error;
      }),
      (space) => spaces.putIfAbsent(
        space,
        () => loadSpace(space).catchError((Object error) {
          spaces.remove(space);
          throw error;
        }),
      ),
    );
  }

  Future<bool> allows(String conversationId) =>
      _allows(conversationId, () {}, api.getBlockedUsers, loadSpace);

  Future<bool> _allows(
    String conversationId,
    void Function() check,
    Future<List<BlockedUser>> Function() loadBlocks,
    Future<SpaceDetail?> Function(String) spaceDetail,
  ) async {
    check();
    final dir = directory();
    final identity = dir.selfIdentityId;
    bool current() {
      check();
      return identical(directory(), dir) && dir.selfIdentityId == identity;
    }

    try {
      final conversation = await (database.select(
        database.conversations,
      )..where((c) => c.id.equals(conversationId))).getSingleOrNull();
      if (!current() || conversation == null) return false;
      if (conversation.organizationId != null && dir.isCompanion) return false;
      if (conversation.type == 'direct') {
        final peer = await dir.identityOf(conversationId);
        if (!current() || isBlocked(peer)) return false;
        final cachedBlock = await (database.select(
          database.backupState,
        )..where((s) => s.key.equals('block:$peer'))).getSingleOrNull();
        if (!current() || cachedBlock != null) return false;
        final blocked = await loadBlocks();
        return current() &&
            !isBlocked(peer) &&
            !blocked.any((user) => user.deviceId.toLowerCase() == peer);
      }
      if (conversation.type != 'group') return false;
      final details = await api.getGroup(conversationId);
      if (!current()) return false;
      final members = await api.getGroupMemberInfos(conversationId);
      var member = false;
      for (final entry in members) {
        check();
        if (await dir.identityOf(entry.deviceId) == identity &&
            entry.role != 'auditor') {
          member = true;
        }
      }
      if (!current() || !member) return false;
      if (dir.isCompanion && details.raw['organizationId'] != null) {
        return false;
      }
      // A standalone group may have moved into a space since the local row was
      // written. Consult the current server detail before applying its policy.
      final rawSpace = details.raw['space'];
      final serverSpace = rawSpace is Map ? rawSpace['spaceId'] : null;
      final spaceId = serverSpace is String
          ? serverSpace
          : conversation.spaceId;
      if (rawSpace is Map && rawSpace['archived'] == true) return false;
      if (spaceId != null) {
        final detail = await spaceDetail(spaceId);
        return current() &&
            detail != null &&
            writableChannel(detail, conversationId);
      }
      return current();
    } on SpaceApiException catch (error) {
      if (error.status != 429) return false;
      final request = RequestOptions(path: '/spaces');
      // Match the importer's existing transport retry, retaining Retry-After.
      throw DioException(
        requestOptions: request,
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: request,
          statusCode: 429,
          headers: Headers.fromMap({
            if (error.retryAfter != null) 'retry-after': [error.retryAfter!],
          }),
        ),
      );
    } on DioException catch (error) {
      // A retryable capacity response is not a permanent permission denial.
      // The durable share importer honors Retry-After before revalidating.
      if (error.response?.statusCode == 429) rethrow;
      return false;
    } on Object {
      // Offline/unknown permission cannot turn a retained history row into a
      // new share destination. The staged draft remains available for retry.
      return false;
    }
  }

  static bool writableChannel(SpaceDetail detail, String groupId) {
    final channel = detail.channels
        .where((c) => c.groupId == groupId)
        .firstOrNull;
    return detail.fresh &&
        detail.keyState == SpaceKeyState.ready &&
        detail.state != null &&
        !detail.rekeyPending &&
        channel != null &&
        channel.isMember &&
        !channel.archived &&
        !channel.rekeyPending &&
        channel.name != null;
  }
}

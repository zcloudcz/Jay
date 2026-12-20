import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/storage/database.dart';
import '../channels/channels_controller.dart';
import '../devices/device_service.dart';
import 'notification_service.dart';

/// What a notification needs of somebody who is not a contact.
typedef RemoteProfile = ({bool isBot, String? name});

/// From the answer of `GET /devices/{id}/profile`: the display name, else
/// the handle (the order the chat list uses for a contact).
RemoteProfile remoteProfileOf(Map<String, dynamic> profile) {
  String? text(Object? value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : null;
  return (
    isBot: profile['isBot'] == true,
    name: text(profile['displayName']) ?? text(profile['userHandle']),
  );
}

/// [NotificationDirectory] over the app's database and controllers. Names
/// follow the chat list exactly (conversation title, else the contact's
/// display name, else its handle), so a notification never names a chat
/// differently than the list does.
class AppNotificationDirectory implements NotificationDirectory {
  AppNotificationDirectory({
    required AppDatabase database,
    required DeviceService devices,
    required ChannelsController channels,
    Future<RemoteProfile> Function(String identityId)? remoteProfile,
  }) : _db = database,
       _directory = (() => devices.isOpen ? devices.directory : null),
       _channelName = ((id) => channels.channel(id)?.name),
       _remoteProfile = remoteProfile;

  /// For a push wake without the app (spec 2026-12-19-background-sync):
  /// the same names from the same tables, without the app's controllers.
  /// Channel posts are not synced in the background, so no channel names.
  AppNotificationDirectory.headless({
    required AppDatabase database,
    required DeviceDirectory directory,
    Future<RemoteProfile> Function(String identityId)? remoteProfile,
  }) : _db = database,
       _directory = (() => directory),
       _channelName = ((_) => null),
       _remoteProfile = remoteProfile;

  final AppDatabase _db;
  final DeviceDirectory? Function() _directory;
  final String? Function(String channelId) _channelName;

  /// The server's public profile of an identity that is not a contact
  /// (somebody met in a group): `isBot`, so a bot's reactions stay quiet
  /// too (spec 2026-11-11-bot-ack-reactions N3), and the name, so the
  /// notification of a group message says who wrote it (review 4 of
  /// 1.8.0: only `isBot` was kept and such a sender was shown nameless).
  /// Asked once per identity and run; a failed lookup is UNKNOWN (null,
  /// never "not a bot": a "bots only" mute must not open on a network
  /// error) and is asked again next time.
  final Future<RemoteProfile> Function(String identityId)? _remoteProfile;
  final _remoteProfiles = <String, Future<RemoteProfile>>{};

  @override
  String? get selfIdentityId => _directory()?.selfIdentityId;

  @override
  Future<({bool group, String? title})> conversation(
    String conversationId,
  ) async {
    final row = await (_db.select(
      _db.conversations,
    )..where((c) => c.id.equals(conversationId))).getSingleOrNull();
    final group = row?.type == 'group';
    if (row?.title != null) return (group: group, title: row!.title);
    if (group) return (group: true, title: null);
    return (group: false, title: (await contact(conversationId)).name);
  }

  @override
  Future<({String? name, bool? isBot})> contact(String identityId) async {
    final row = await (_db.select(
      _db.contacts,
    )..where((c) => c.deviceId.equals(identityId))).getSingleOrNull();
    if (row != null) {
      return (name: row.displayName ?? row.userHandle, isBot: row.isBot);
    }
    // Nothing to ask (a test, a build without the lookup): no name, and
    // "not a bot" as before.
    if (_remoteProfile == null) return (name: null, isBot: false);
    final profile = await _remote(identityId);
    return (name: profile?.name, isBot: profile?.isBot);
  }

  Future<RemoteProfile?> _remote(String identityId) async {
    final key = identityId.toLowerCase();
    try {
      return await (_remoteProfiles[key] ??= _remoteProfile!(
        identityId,
      ).timeout(const Duration(seconds: 5)));
    } catch (_) {
      _remoteProfiles.remove(key);
      return null;
    }
  }

  @override
  Future<String> identityOfDevice(String deviceId) async =>
      await _directory()?.identityOf(deviceId) ?? deviceId.toLowerCase();

  @override
  String? channelName(String channelId) => _channelName(channelId);
}

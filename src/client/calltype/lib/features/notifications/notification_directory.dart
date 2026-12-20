import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/storage/database.dart';
import '../channels/channels_controller.dart';
import '../devices/device_service.dart';
import 'notification_service.dart';

/// [NotificationDirectory] over the app's database and controllers. Names
/// follow the chat list exactly (conversation title, else the contact's
/// display name, else its handle), so a notification never names a chat
/// differently than the list does.
class AppNotificationDirectory implements NotificationDirectory {
  AppNotificationDirectory({
    required AppDatabase database,
    required DeviceService devices,
    required ChannelsController channels,
    Future<bool> Function(String identityId)? remoteIsBot,
  }) : _db = database,
       _directory = (() => devices.isOpen ? devices.directory : null),
       _channelName = ((id) => channels.channel(id)?.name),
       _remoteIsBot = remoteIsBot;

  /// For a push wake without the app (spec 2026-12-19-background-sync):
  /// the same names from the same tables, without the app's controllers.
  /// Channel posts are not synced in the background, so no channel names.
  AppNotificationDirectory.headless({
    required AppDatabase database,
    required DeviceDirectory directory,
    Future<bool> Function(String identityId)? remoteIsBot,
  }) : _db = database,
       _directory = (() => directory),
       _channelName = ((_) => null),
       _remoteIsBot = remoteIsBot;

  final AppDatabase _db;
  final DeviceDirectory? Function() _directory;
  final String? Function(String channelId) _channelName;

  /// The server's `isBot` for an identity that is not a contact (e.g. a bot
  /// met in a group), so its reactions stay quiet too (spec
  /// 2026-11-11-bot-ack-reactions N3). Asked once per identity and run; a
  /// failed lookup is UNKNOWN (null, never "not a bot": a "bots only"
  /// mute must not open on a network error) and is asked again next time.
  final Future<bool> Function(String identityId)? _remoteIsBot;
  final _remoteBots = <String, Future<bool>>{};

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
    return (
      name: row?.displayName ?? row?.userHandle,
      isBot: row?.isBot ?? await _remoteBot(identityId),
    );
  }

  Future<bool?> _remoteBot(String identityId) async {
    final lookup = _remoteIsBot;
    // Nothing to ask (a test, a build without the lookup): as before.
    if (lookup == null) return false;
    final key = identityId.toLowerCase();
    try {
      return await (_remoteBots[key] ??= lookup(
        identityId,
      ).timeout(const Duration(seconds: 5)));
    } catch (_) {
      _remoteBots.remove(key);
      return null;
    }
  }

  @override
  Future<String> identityOfDevice(String deviceId) async =>
      await _directory()?.identityOf(deviceId) ?? deviceId.toLowerCase();

  @override
  String? channelName(String channelId) => _channelName(channelId);
}

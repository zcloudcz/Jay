import 'dart:convert';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/devices/fanout_sender.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/signalr_client.dart';
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/spaces/space_control_sender.dart'
    show spaceControlPayload;
import 'package:calltype_core/storage/database.dart';
import 'package:uuid/uuid.dart';
import '../chat/message_inbox_service.dart' show MessageProcessingQueue;
import 'profile_types.dart';

abstract interface class ProfileControlSender {
  Future<void> send({
    required String identity,
    required String device,
    required String type,
    required String body,
  });
}

/// Unlike older space controls, profiles NEVER fall back to a plain relay,
/// even for a primary. Both relays bind the intended identity at delivery.
class HubProfileControlSender implements ProfileControlSender {
  HubProfileControlSender({
    required this.db,
    required this.directory,
    required this.sessions,
    required this.api,
    required this.hub,
    required this.capabilities,
  });
  final AppDatabase db;
  final DeviceDirectory Function() directory;
  final SessionManager sessions;
  final ApiClient api;
  final SignalRClient hub;
  final CapabilityDirectory capabilities;

  @override
  Future<void> send({
    required String identity,
    required String device,
    required String type,
    required String body,
  }) => MessageProcessingQueue.forDatabase(db).run(() async {
    if (type != profileType && type != profileSyncType) {
      throw ArgumentError('Not a profile control');
    }
    if (utf8.encode(body).length > 256 * 1024) {
      throw ArgumentError('Profile control too large');
    }
    final dir = directory();
    final own = identity == dir.selfIdentityId;
    if ((type == profileSyncType) != own ||
        !(await dir.devicesOf(identity)).contains(device) ||
        device == dir.selfDeviceId ||
        !(await capabilities.withCapability([
          device,
        ], capabilityProfile)).contains(device)) {
      throw StateError('Profile target unavailable');
    }
    if (own &&
        (hub.ownDeviceRelayUnsupported || hub.ownIdentityRelayUnsupported)) {
      throw const OwnDeviceRelayUnsupported();
    }
    if (!own && hub.identityRelayUnsupported) {
      throw const IdentityRelayUnsupported();
    }
    final id = const Uuid().v4();
    final payload = spaceControlPayload(
      id: id,
      type: type,
      body: body,
      toIdentity: identity,
      createdAt: DateTime.now().toUtc(),
    );
    final envelope = (await FanoutSender(
      directory: dir,
      sessions: sessions,
      apiClient: api,
    ).encryptTo([device], payload))[device];
    if (envelope == null) {
      throw StateError('Profile recipient has no key bundle');
    }
    if (own) {
      await hub.sendOwnDeviceMessage(
        device,
        envelope,
        messageId: id,
        identityId: identity,
        namedOnly: true,
      );
    } else {
      await hub.sendIdentityDeviceMessage(
        identity,
        device,
        envelope,
        messageId: id,
      );
    }
  });
}

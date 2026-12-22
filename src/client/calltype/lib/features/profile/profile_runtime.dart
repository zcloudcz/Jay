import 'dart:async';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/signalr_client.dart';
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/storage/database.dart';
import '../chat/message_inbox_service.dart';
import '../devices/device_service.dart';
import 'profile_api.dart';
import 'profile_groups.dart';
import 'profile_retry.dart';
import 'profile_audience.dart';
import 'profile_distribution.dart';
import 'profile_sender.dart';
import 'profile_service.dart';
import 'profile_store.dart';
import 'profile_types.dart';

/// Application lifetime wiring. No widget lifecycle, route, or UI state is
/// touched; Codex consumes [profiles] through the provider in main.dart.
class ProfileRuntime {
  ProfileRuntime({
    required this.db,
    required this.api,
    required this.devices,
    required this.sessions,
    required this.hub,
  }) {
    profiles = ProfileService(
      store: ProfileStore.of(db),
      api: HttpProfileApi(api),
      self: () => devices.isOpen ? devices.directory.selfIdentityId : '',
    );
    final caps = capabilities = CapabilityDirectory(api: api.spaces);
    distribution = ProfileDistribution(
      profiles: profiles,
      sender: HubProfileControlSender(
        db: db,
        directory: () => devices.directory,
        sessions: sessions,
        api: api,
        hub: hub,
        capabilities: caps,
      ),
      audience: CurrentProfileAudience(db, api, () => devices.directory).load,
      verifiedDevices: _verifiedDevices,
      capableDevices: (ids) => caps.withCapability(ids, capabilityProfile),
      selfDevice: () => devices.directory.selfDeviceId,
    );
    retry = ProfileRetry(
      active: () => !_paused && devices.isOpen && hub.connected,
      attempt: () async {
        // A newly linked companion can publish profile1 just after the first
        // proactive pass. Re-query on retries instead of caching that absence.
        capabilities.invalidate();
        await distribution.sync();
        return distribution.needsOwnCapabilityRetry ||
            distribution.needsAudienceRetry;
      },
    );
  }
  final AppDatabase db;
  final ApiClient api;
  final DeviceService devices;
  final SessionManager sessions;
  final SignalRClient hub;
  late final ProfileService profiles;
  late final ProfileDistribution distribution;
  late final CapabilityDirectory capabilities;
  late final ProfileRetry retry;
  DeviceDirectory? _boundDirectory;
  StreamSubscription<DeviceListChange>? _directoryChanges;
  final _subscriptions = <StreamSubscription<dynamic>>[];
  bool _paused = false;
  bool _wasOpen = false;
  Future<void> _groupHints = Future.value();

  Future<List<String>> _verifiedDevices(String identity) =>
      MessageProcessingQueue.forDatabase(db).run(() async {
        final dir = devices.directory;
        Future<void> pin(String device) async {
          if (!await sessions.hasSession(device)) {
            await sessions.initiateSession(
              device,
              await api.getKeyBundle(device),
            );
          }
        }

        if (identity == dir.selfIdentityId) {
          return dir.refreshOwnDevices(ensurePinned: pin);
        }
        await dir.refresh(identity, ensurePinned: pin);
        return dir.devicesOf(identity);
      });

  void start() {
    _wasOpen = devices.isOpen;
    devices.addListener(_deviceOpened);
    _bindDirectory();
    _subscriptions.add(
      devices.ownLinkEvents.listen((_) {
        capabilities.invalidate();
        profiles.refreshLocal();
        trigger();
      }),
    );
    _subscriptions.add(
      hub.onGroupChanged.listen((event) {
        final id = event['groupId'];
        if (_paused ||
            !devices.isOpen ||
            id is! String ||
            !ProfileCipher.validId(id)) {
          return;
        }
        final owner = devices.directory.selfIdentityId;
        // Serialize hints so wiping can drain them before clearing this identity.
        _groupHints = _groupHints
            .then((_) async {
              if (_paused ||
                  !devices.isOpen ||
                  devices.directory.selfIdentityId != owner) {
                return;
              }
              await rememberProfileGroup(db, id);
              trigger();
            })
            .catchError((Object _) {
              trigger();
            });
      }),
    );
    _subscriptions.add(hub.onSpaceChanged.listen((_) => trigger()));
    // Distinct content, not table invalidations: served markers also live in
    // backup_state and must not recursively trigger another distribution pass.
    _subscriptions.add(
      db
          .select(db.backupState)
          .watch()
          .map(
            (rows) => rows
                .where(
                  (r) =>
                      r.key.startsWith('${profileStorePrefix}record:') ||
                      r.key.startsWith('${profileStorePrefix}adopt:') ||
                      r.key.startsWith('block:'),
                )
                .map((r) => '${r.key}=${r.value}')
                .join('|'),
          )
          .distinct()
          .listen((_) {
            profiles.refreshLocal();
            trigger();
          }),
    );
    _subscriptions.add(
      db
          .select(db.contacts)
          .watch()
          .map((rows) => rows.map((r) => '${r.deviceId}:${r.isBot}').join('|'))
          .distinct()
          .listen((_) => trigger()),
    );
    // A brand new group has no prior GroupChanged event on this device.
    _subscriptions.add(
      db
          .select(db.conversations)
          .watch()
          .map(
            (rows) =>
                rows.where((c) => c.type == 'group').map((c) => c.id).join('|'),
          )
          .distinct()
          .listen((_) => trigger()),
    );
  }

  void _bindDirectory() {
    if (!devices.isOpen || identical(_boundDirectory, devices.directory)) {
      return;
    }
    unawaited(_directoryChanges?.cancel());
    _boundDirectory = devices.directory;
    _directoryChanges = _boundDirectory!.changes.listen((change) {
      for (final id in [...change.added, ...change.removed]) {
        capabilities.invalidate(id);
      }
      trigger();
    });
  }

  void _deviceOpened() {
    _bindDirectory();
    if (devices.isOpen && !_wasOpen) {
      _paused = false;
      retry.resume();
      profiles.refreshLocal();
      trigger();
    }
    _wasOpen = devices.isOpen;
  }

  /// Reconnect, own-link completion, and committed local changes all retry the
  /// durable candidate and then serve missing grants. Errors stay retryable.
  void trigger() {
    if (_paused || !devices.isOpen || !hub.connected) return;
    unawaited(retry.trigger());
  }

  Future<void> quiesceForWipe() async {
    _paused = true;
    await retry.pause();
    await _groupHints;
    await profiles.wipe();
  }

  Future<void> dispose() async {
    _paused = true;
    devices.removeListener(_deviceOpened);
    await _directoryChanges?.cancel();
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    await retry.pause();
    await _groupHints;
    profiles.dispose();
  }
}

// ---------------------------------------------------------------------------
// capabilities.dart - device capabilities (A20 publish, A21 query + cache)
// ---------------------------------------------------------------------------
// Contract: arch-spaces-channels.md A20/A21, README D5. Control messages
// that an old app cannot process (space keys, run state, delegation) go only
// to devices that published the matching capability.
//
// WHY the full list at every start: a downgraded app or a rolled back web
// deploy must WITHDRAW what it lost. Publishing only additions would leave a
// stale `spaces1` behind and senders would keep queueing key messages the
// device cannot read.
// ---------------------------------------------------------------------------

import 'space_api.dart';

/// Spaces, space keys and blobs (epic A).
const capabilitySpaces = 'spaces1';

/// Threads (epic B).
const capabilityThreads = 'threads1';

/// Run state and steering (epic D).
const capabilityRuns = 'runs1';

/// Owner-signed bot delegation (epic C).
const capabilityDelegation = 'delegation1';

/// The bot reads the shared canvas (epic F).
const capabilityCanvas = 'canvas1';

/// The device accepts the identity signing key from its own devices
/// (`identity-key`, spec 2026-12-17-any-device-management C2). Published
/// only while `identityKeyCopyEnabled` is on (since 1.6.0), so a holder
/// never queues a key this app would drop. Also the gate of
/// `identity-key-request`: every app that publishes this knows the request.
const capabilityIdentityKey = 'idkey1';

/// The device's [DeviceDirectory] accepts a device list that names a
/// standalone identity it knows as a companion (verified identity
/// transition, spec 2026-12-17-any-device-management, reviews 10 and 11).
/// The hub reads it: a sender WITHOUT it (an app before 1.5.0) may leave a
/// device that brought group rows into its identity out of a fan-out,
/// because it cannot verify the list that names it. With it every device
/// is required, as always.
const capabilityIdentityMove = 'idmove1';

/// The app has group calls (spec 2026-11-08-group-calls). The server rings
/// and pushes a new group call only to devices that publish it: an older
/// app has no call screen, its "Incoming call" push would open a chat with
/// nothing to join. Apps only, never bots.
const capabilityGroupCalls = 'gcall1';

/// The app syncs chat messages in the background when a push wakes it
/// (spec 2026-12-19-background-sync). The server adds `content-available`
/// to the APNs alert only for devices that publish it: an older iOS app
/// woken that way would notify twice. Published by the iOS app only;
/// Android is woken by the unchanged FCM message.
const capabilityBackgroundSync = 'bgsync1';

class CapabilityDirectory {
  CapabilityDirectory({
    required SpaceApi api,
    DateTime Function()? now,
    this.maxAge = const Duration(minutes: 10),
  }) : _api = api,
       _now = now ?? DateTime.now;

  final SpaceApi _api;
  final DateTime Function() _now;

  /// Senders cache an answer for at most 10 minutes (A21).
  final Duration maxAge;

  final _cache = <String, ({Set<String> caps, DateTime at})>{};

  /// A20: publishes [capabilities] as the complete list of [deviceId].
  Future<void> publish(String deviceId, Iterable<String> capabilities) =>
      _api.putCapabilities(deviceId, capabilities.toSet().toList()..sort());

  /// Capabilities of each device in [deviceIds] (unknown devices get an
  /// empty set). Answers younger than [maxAge] come from the cache.
  Future<Map<String, Set<String>>> of(Iterable<String> deviceIds) async {
    final now = _now();
    final ids = {for (final d in deviceIds) d.toLowerCase()};
    final missing = [
      for (final id in ids)
        if (_cache[id] == null || now.difference(_cache[id]!.at) > maxAge) id,
    ];
    for (var i = 0; i < missing.length; i += 256) {
      final chunk = missing.sublist(
        i,
        i + 256 > missing.length ? missing.length : i + 256,
      );
      final answer = await _api.queryCapabilities(chunk);
      for (final id in chunk) {
        _cache[id] = (caps: (answer[id] ?? const []).toSet(), at: now);
      }
    }
    return {for (final id in ids) id: _cache[id]!.caps};
  }

  /// The subset of [deviceIds] that published [capability].
  Future<List<String>> withCapability(
    Iterable<String> deviceIds,
    String capability,
  ) async {
    final caps = await of(deviceIds);
    return [
      for (final e in caps.entries)
        if (e.value.contains(capability)) e.key,
    ];
  }

  void invalidate([String? deviceId]) =>
      deviceId == null ? _cache.clear() : _cache.remove(deviceId);
}

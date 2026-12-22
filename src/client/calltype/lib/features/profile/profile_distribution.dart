import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'profile_sender.dart';
import 'profile_service.dart';
import 'profile_types.dart';

/// One complete pass per trigger. Persisted per-device receipts survive restart;
/// only the checked relay's successful return counts as served. No timer loops.
class ProfileDistribution {
  ProfileDistribution({
    required this.profiles,
    required this.sender,
    required this.audience,
    required this.verifiedDevices,
    required this.capableDevices,
    required this.selfDevice,
  });
  final ProfileService profiles;
  final ProfileControlSender sender;
  final Future<Set<String>> Function() audience;
  final Future<List<String>> Function(String identity) verifiedDevices;
  final Future<List<String>> Function(Iterable<String>) capableDevices;
  final String Function() selfDevice;
  Future<void>? _running;
  bool needsOwnCapabilityRetry = false;

  bool _again = false;
  Future<void> sync() {
    _again = true;
    return _running ??= _drain().whenComplete(() => _running = null);
  }

  Future<void> _drain() async {
    while (_again) {
      _again = false;
      await _sync();
    }
  }

  Future<void> _sync() async {
    final owner = profiles.self();
    if (!ProfileCipher.validId(owner)) return;
    await profiles.retryPending();
    var record = await profiles.own();
    final head = await profiles.api.head();
    // A server removal is authoritative over a restored older photo. A newer
    // photo cannot be reconstructed without its grant from an own holder.
    if (head.id == null && (record?.grant.version ?? 0) < head.version) {
      await profiles.receive(
        owner,
        ProfileGrant(version: head.version).encode(),
      );
      record = await profiles.own();
    }
    final eligible = await audience();
    if (profiles.self() != owner) throw StateError('Profile identity changed');
    final previous = await profiles.store.read('audience:$owner');
    final old = previous?['ids'];
    final lost =
        old is List &&
        old.whereType<String>().any((id) => !eligible.contains(id));
    if (record != null &&
        !record.grant.removed &&
        lost &&
        previous?['version'] == record.grant.version &&
        head.version == record.grant.version &&
        head.id == record.grant.avatarId) {
      // Cached copies cannot be recalled. Re-encryption stops fetching the old
      // server object, and the fresh key only goes to the remaining audience.
      final jpeg = await profiles.photo(owner);
      if (jpeg == null) throw StateError('Profile rotation source unavailable');
      await profiles.setPhoto(jpeg);
      record = await profiles.own();
    }
    final currentHead = await profiles.api.head();
    final current =
        record != null &&
        currentHead.version == record.grant.version &&
        currentHead.id == record.grant.avatarId;
    if (current) {
      // Record the key's effective audience before relay attempts. A relay
      // outage must not repeatedly rotate an already-published replacement.
      await profiles.store.write('audience:$owner', {
        'ids': eligible.toList()..sort(),
        'version': record.grant.version,
      });
      for (final identity in eligible) {
        final devices = await capableDevices(await verifiedDevices(identity));
        for (final device in devices) {
          await _send(
            owner: owner,
            identity: identity,
            device: device,
            type: profileType,
            recordOwner: owner,
            record: record,
          );
        }
      }
    }
    // Push EVERY known peer descriptor as well as our own to late-linked
    // companions. No peer needs to be online and no key request is required.
    final ownTargets = await verifiedDevices(owner);
    final ownDevices = await capableDevices(ownTargets);
    final section = await profiles.store.export();
    final hasContent = (section['records'] as List).any(
      (row) => (row as Map)['owner'] != owner || current,
    );
    needsOwnCapabilityRetry =
        hasContent &&
        ownTargets.any((id) => id != selfDevice() && !ownDevices.contains(id));
    for (final raw in section['records'] as List) {
      final row = raw as Map;
      final recordOwner = row['owner'] as String;
      final entry = ProfileRecord.parse(row)!;
      if (recordOwner == owner && !current) continue;
      for (final device in ownDevices) {
        if (device == selfDevice()) continue;
        await _send(
          owner: owner,
          identity: owner,
          device: device,
          type: profileSyncType,
          recordOwner: recordOwner,
          record: entry,
        );
      }
    }
  }

  Future<void> _send({
    required String owner,
    required String identity,
    required String device,
    required String type,
    required String recordOwner,
    required ProfileRecord record,
  }) async {
    if (profiles.self() != owner) throw StateError('Profile identity changed');
    final digest = sha256
        .convert(utf8.encode(record.grant.encode()))
        .toString();
    final marker = 'served:$owner:$identity:$device:$recordOwner';
    if ((await profiles.store.read(marker))?['digest'] == digest) return;
    final body = type == profileType
        ? record.grant.encode()
        : jsonEncode({
            'v': 1,
            'records': [
              {
                'owner': recordOwner,
                // Include our own durable ciphertext, not cached plaintext. Peer
                // descriptors stay small; their images are fetched independently.
                ...ProfileRecord(
                  record.grant,
                  ciphertext: recordOwner == owner ? record.ciphertext : null,
                ).toJson(),
              },
            ],
          });
    await sender.send(
      identity: identity,
      device: device,
      type: type,
      body: body,
    );
    if (profiles.self() != owner) throw StateError('Profile identity changed');
    await profiles.store.write(marker, {'digest': digest});
  }
}

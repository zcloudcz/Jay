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
    this.now = DateTime.now,
  });
  final ProfileService profiles;
  final ProfileControlSender sender;
  final Future<Set<String>> Function() audience;
  final Future<List<String>> Function(String identity) verifiedDevices;
  final Future<List<String>> Function(Iterable<String>) capableDevices;
  final String Function() selfDevice;
  final DateTime Function() now;
  // Relay acceptance is not a recipient acknowledgement (blocks and queue TTL).
  // Re-serve unchanged grants on a later pass instead of suppressing forever.
  static const receiptLifetime = Duration(days: 7);
  Future<void>? _running;
  bool needsOwnCapabilityRetry = false;
  bool needsAudienceRetry = false;
  static const identitiesPerPass = 8;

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
    needsAudienceRetry = false;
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
    // A large or unavailable peer audience must never starve own companions.
    Object? ownFailure;
    StackTrace? ownFailureStack;
    try {
      await _syncOwn(
        owner,
        record,
        head.version == record?.grant.version &&
            head.id == record?.grant.avatarId,
      );
    } catch (error, stack) {
      if (profiles.self() != owner) rethrow;
      // An unavailable companion must not prevent ordinary peers being served.
      // Own-device receipts keep the successful part of this pass idempotent.
      ownFailure = error;
      ownFailureStack = stack;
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
      await profiles.setPhoto(jpeg, expected: record.grant);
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
      final ids = eligible.toList()..sort();
      final signature = '${record.grant.encode()}:${ids.join(',')}';
      final workKey = 'distribution:$owner';
      final saved = await profiles.store.read(workKey);
      final remaining =
          saved?['signature'] == signature && saved?['remaining'] is List
          ? (saved!['remaining'] as List).cast<String>().toList()
          : ids.toList();
      needsAudienceRetry = remaining.isNotEmpty;
      Future<void> checkpoint() => profiles.store.write(workKey, {
        'signature': signature,
        'remaining': remaining,
      });
      await checkpoint();
      // Bound API use per retry and query capabilities for the entire batch.
      // Retain the cursor across rate limits and process restarts, while still
      // loading the live audience before every send (never resume stale access).
      final batch = <String, List<String>>{};
      Object? failure;
      StackTrace? failureStack;
      void failed(Object error, StackTrace stack) {
        if (profiles.self() != owner) {
          throw StateError('Profile identity changed');
        }
        failure ??= error;
        failureStack ??= stack;
      }

      void defer(String identity) {
        remaining.remove(identity);
        remaining.add(identity);
      }

      for (final identity in remaining.take(identitiesPerPass).toList()) {
        try {
          batch[identity] = await verifiedDevices(identity);
        } catch (error, stack) {
          // A bad device list must not starve unrelated identities, including
          // those beyond this bounded batch. Retry failures at the queue tail.
          failed(error, stack);
          defer(identity);
          await checkpoint();
        }
      }
      final capable = (await capableDevices(
        batch.values.expand((ids) => ids),
      )).toSet();
      for (final entry in batch.entries) {
        var complete = entry.value.isNotEmpty;
        for (final device in entry.value) {
          if (!capable.contains(device)) {
            // Old clients may upgrade without a membership or profile event.
            // Keep them in the bounded retry queue, with successful devices
            // protected by their durable receipts on subsequent passes.
            complete = false;
            continue;
          }
          try {
            await _send(
              owner: owner,
              identity: entry.key,
              device: device,
              type: profileType,
              recordOwner: owner,
              record: record,
            );
          } catch (error, stack) {
            failed(error, stack);
            complete = false;
          }
        }
        if (complete) {
          remaining.remove(entry.key);
        } else {
          defer(entry.key);
        }
        await checkpoint();
      }
      needsAudienceRetry = remaining.isNotEmpty;
      if (!needsAudienceRetry) await profiles.store.delete(workKey);
      if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
    }
    // Rotation may have published a replacement after the early own sync.
    if (record?.grant.version != head.version) {
      await _syncOwn(owner, record, current);
    }
    if (ownFailure != null) {
      Error.throwWithStackTrace(ownFailure, ownFailureStack!);
    }
  }

  Future<void> _syncOwn(
    String owner,
    ProfileRecord? record,
    bool current,
  ) async {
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
    Object? failure;
    StackTrace? failureStack;
    for (final raw in section['records'] as List) {
      final row = raw as Map;
      final recordOwner = row['owner'] as String;
      final entry = ProfileRecord.parse(row)!;
      if (recordOwner == owner && !current) continue;
      for (final device in ownDevices) {
        if (device == selfDevice()) continue;
        try {
          await _send(
            owner: owner,
            identity: owner,
            device: device,
            type: profileSyncType,
            recordOwner: recordOwner,
            record: entry,
          );
        } catch (error, stack) {
          if (profiles.self() != owner) rethrow;
          failure ??= error;
          failureStack ??= stack;
        }
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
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
    final receipt = await profiles.store.read(marker);
    final sentAt = receipt?['sentAt'];
    final age = sentAt is int ? now().millisecondsSinceEpoch - sentAt : null;
    if (receipt?['digest'] == digest &&
        age != null &&
        age >= 0 &&
        age < receiptLifetime.inMilliseconds) {
      return;
    }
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
    await profiles.store.write(marker, {
      'digest': digest,
      'sentAt': now().millisecondsSinceEpoch,
    });
  }
}

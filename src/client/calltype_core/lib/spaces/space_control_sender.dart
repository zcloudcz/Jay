// ---------------------------------------------------------------------------
// space_control_sender.dart - single-device delivery of space key messages
// ---------------------------------------------------------------------------
// Contract: arch-spaces-channels.md section 5.4. `space-key` and
// `space-key-request` go to ONE device at a time with the silent reliable
// hub call (no push, no fan-out completeness check), only to devices that
// published `spaces1`; SpaceService picks the devices, this file only
// encrypts and sends. A `space-key` for a device of our OWN identity goes
// through the hub's checked own-device relay instead: the server delivers
// it only while both devices are in one device list (a companion revoked
// a moment ago gets nothing), and since 1.5.0 only while that list is the
// one of the identity the message was built for.
//
// EVERY message for a device of ANOTHER identity, whatever its type, goes
// through the identity-bound relay: delivered only while the device is in
// that identity's current list (1.6.0; before, only `space-key` did, and
// signed bot delegation lists reached devices a bot had removed). On a
// server without that relay the message goes to the identity's primary
// only, and a signed delegation list goes nowhere. There is NO path that
// hands a message for another identity's companion to the plain relay,
// whichever function asked for the send (spec
// 2026-12-17-any-device-management, "Keys for other members" and
// "One delivery rule").
// ---------------------------------------------------------------------------

import 'dart:convert';
import 'dart:math';

import 'package:calltype_protocol/messaging/bot_delegation.dart'
    show botDelegationRequestType, botDelegationType;
import 'package:calltype_protocol/messaging/identity_key.dart'
    show identityKeyRequestType, identityKeyType;
import 'package:calltype_protocol/messaging/space_key.dart' show spaceKeyType;

import '../devices/fanout_sender.dart';
import '../network/signalr_client.dart';

abstract interface class SpaceControlSender {
  /// Sends a control message of [type] with [body] to the single device
  /// [deviceId] of identity [toIdentity].
  Future<void> send({
    required String deviceId,
    required String toIdentity,
    required String type,
    required String body,
  });
}

/// A sender with its own send queue that can check a condition INSIDE that
/// queue, right before it encrypts.
///
/// WHY: the app runs device-list refreshes and every ratchet use in one
/// queue. A check made before the message entered the queue can be stale by
/// the time it is encrypted (a revocation was stored in between); a check
/// inside the queue cannot.
abstract interface class GuardedSpaceControlSender
    implements SpaceControlSender {
  /// Like [send], but only when [allowed] answers true inside the queue.
  /// Returns whether the message was sent.
  Future<bool> sendIf({
    required String deviceId,
    required String toIdentity,
    required String type,
    required String body,
    required Future<bool> Function() allowed,
  });
}

/// The payload of a direct control message (same shape as form responses):
/// `{v:1, id, type, body, groupId:null, to, createdAt}`.
String spaceControlPayload({
  required String id,
  required String type,
  required String body,
  required String toIdentity,
  required DateTime createdAt,
}) => jsonEncode({
  'v': 1,
  'id': id,
  'type': type,
  'body': body,
  'groupId': null,
  'to': toIdentity,
  'createdAt': createdAt.toUtc().toIso8601String(),
});

/// [SpaceControlSender] over the pairwise sessions ([FanoutSender.encryptTo])
/// and the hub's silent single-device call.
class HubSpaceControlSender implements SpaceControlSender {
  HubSpaceControlSender({
    required FanoutSender fanout,
    required SignalRClient hub,
    DateTime Function()? now,
    Random? random,
  }) : _fanout = fanout,
       _hub = hub,
       _now = now ?? DateTime.now,
       _random = random ?? Random.secure();

  final FanoutSender _fanout;
  final SignalRClient _hub;
  final DateTime Function() _now;
  final Random _random;

  @override
  Future<void> send({
    required String deviceId,
    required String toIdentity,
    required String type,
    required String body,
  }) async {
    final id = newSpaceUuid(_random);
    final payload = spaceControlPayload(
      id: id,
      type: type,
      body: body,
      toIdentity: toIdentity,
      createdAt: _now(),
    );
    // Keys for our own devices only through the relay that checks, at
    // delivery, that the recipient still is one (section 5.4). Requests
    // keep the plain silent relay and its rules.
    final toSelf =
        toIdentity.toLowerCase() == _fanout.selfIdentityId.toLowerCase();
    // The identity signing key exists for own devices only: there is no
    // plain-relay path for it at all (spec 2026-12-17-any-device-management
    // C2), so a caller bug cannot send it to somebody else.
    // The request for it (1.6.0) follows the same rule: a holder acts on
    // it only when it came from its own identity, and the named relay is
    // what proves that.
    final identityKeyFlow =
        type == identityKeyType || type == identityKeyRequestType;
    if (identityKeyFlow && !toSelf) {
      throw ArgumentError.value(toIdentity, 'toIdentity', 'own devices only');
    }
    final own = (type == spaceKeyType || identityKeyFlow) && toSelf;
    // Anything for a device of ANOTHER identity. WHY decided HERE and not
    // by the caller: seven functions send a space key (new member, channel
    // member, channel create, request answer, three rotation paths), and
    // delegation lists, delegation requests, run queries and key requests
    // each have their own caller, all working from a STORED copy of the
    // other identity's device list. A check each of them has to remember
    // was missed in two review rounds; the sender is the one place every
    // one of them passes.
    //
    // WHY no list of types (1.6.0): the rule used to read "a space key is
    // bound". Every type added later was unprotected by default, and the
    // signed delegation list (who may command a bot, with which scopes)
    // went to devices the bot had removed from its list, live and from
    // the queue. Now the default is the checked relay and nothing has to
    // be remembered for a new type.
    final bound = !toSelf;
    // The primary IS the identity (membership names it): it needs no list
    // to be a valid recipient, so it is the one device an old server may
    // still be sent a message for through the plain relay.
    final isPrimary = deviceId.toLowerCase() == toIdentity.toLowerCase();
    // ... except a signed delegation list. A grant or a revocation has no
    // unchecked path at all: on a server that cannot bind it, it is not
    // sent (the edit stays pending and is sent again after the server was
    // updated). The plain relay keeps no binding for the replay, and a
    // revocation that only looks delivered is worse than one that visibly
    // waits.
    final plainFallback = isPrimary && type != botDelegationType;
    // Known old server: fail before the ratchet moves for nothing.
    // The identity key has no relay at all on a server that cannot check
    // WHOSE own device the recipient is (see sendOwnDeviceMessage).
    final namedOnly = identityKeyFlow;
    if (own &&
        (_hub.ownDeviceRelayUnsupported ||
            (namedOnly && _hub.ownIdentityRelayUnsupported))) {
      throw const OwnDeviceRelayUnsupported();
    }
    if (bound && !plainFallback && _hub.identityRelayUnsupported) {
      throw const IdentityRelayUnsupported();
    }
    final envelope = (await _fanout.encryptTo([
      deviceId,
    ], payload))[deviceId.toLowerCase()];
    if (envelope == null) {
      // The device's key bundle is gone (404): nothing was encrypted. A key
      // for an own device must not look delivered, or the caller writes its
      // served marker and never tries again once the bundle is back.
      // Messages to other members keep the old rule (a vanished device is
      // skipped; it asks for its keys itself when it returns).
      //
      // A delegation list or request for a bot device is no such message
      // (review 2 of 1.6.0): nothing asks again for it. Returning here
      // looked like a send, the bound relay that would have answered
      // NotIdentityDevice was never reached, and the caller kept waiting
      // for an answer of a device that no longer exists. The caller is
      // told and re-reads the bot's device list.
      if (own ||
          type == botDelegationType ||
          type == botDelegationRequestType) {
        throw SpaceControlUndelivered(deviceId);
      }
      return;
    }
    if (own) {
      // [toIdentity] is the identity this message was BUILT for (the
      // caller's, read before it encrypted); the server requires both
      // devices to be in it when the message leaves.
      await _hub.sendOwnDeviceMessage(
        deviceId,
        envelope,
        messageId: id,
        identityId: toIdentity.toLowerCase(),
        namedOnly: namedOnly,
      );
    } else if (bound) {
      try {
        await _hub.sendIdentityDeviceMessage(
          toIdentity,
          deviceId,
          envelope,
          messageId: id,
        );
      } on IdentityRelayUnsupported {
        // An old server cannot check a companion: it gets nothing (its
        // primary serves it over the own-device relay, or it asks).
        if (!plainFallback) rethrow;
        await _hub.sendMessage(deviceId, envelope, messageId: id, silent: true);
      }
    } else {
      // Only a request to one of OUR OWN devices is left here
      // (`space-key-request`): it carries no secret, and its answer comes
      // back through the checked own-device relay or not at all.
      await _hub.sendMessage(deviceId, envelope, messageId: id, silent: true);
    }
  }
}

/// A key message for an own device, or a delegation message for a bot
/// device, could not be encrypted (no key bundle for it), so nothing
/// reached the hub. The caller must not record the device as served.
class SpaceControlUndelivered implements Exception {
  const SpaceControlUndelivered(this.deviceId);
  final String deviceId;

  @override
  String toString() => 'SpaceControlUndelivered($deviceId)';
}

/// A random v4 UUID in canonical lower-case form (ids of spaces, channels,
/// invites and operations are generated by the client).
String newSpaceUuid([Random? random]) {
  final rng = random ?? Random.secure();
  final b = [for (var i = 0; i < 16; i++) rng.nextInt(256)];
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final hex = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

// ---------------------------------------------------------------------------
// signer_resolver.dart - authenticated signing keys of blob and key authors
// ---------------------------------------------------------------------------
// Contract: arch-spaces-channels.md section 5.2 ("SignerResolver").
//
// Works from an EMPTY identity store with every peer offline, which is what a
// join by link needs (Buzz regression "invited member ends up with no
// channels"): the trust roots are, in this order,
//   1. the inviter's signing key from the invite grant (opened only with the
//      link secret, so the server cannot swap it),
//   2. an identity pin this device already holds (`identityKey|signingKey`,
//      written by SessionManager or by step 3 here),
//   3. the server's signed key bundle, verified and pinned on first use: the
//      same trust on first use as the first message to a new contact.
// A companion author is resolved through its primary's signed device list.
//
// WHY step 3 uses the key bundle although it consumes a one-time pre-key: it
// is the only server object that carries a device's signing key with the
// self signature the pin format needs, and it is fetched once per identity
// (the pin answers every later lookup).
// ---------------------------------------------------------------------------

import 'dart:convert';

import 'package:calltype_protocol/crypto/device_list.dart';
import 'package:calltype_protocol/crypto/key_manager.dart';
import 'package:calltype_protocol/crypto/space_crypto.dart';
import 'package:calltype_protocol/store/protocol_store.dart';

import 'space_api.dart';

/// Outcome of a lookup: exactly one of [signingKey] and [error].
class SignerLookup {
  const SignerLookup.found(List<int> this.signingKey) : error = null;
  const SignerLookup.failed(SpaceBlobError this.error) : signingKey = null;

  /// Ed25519 public key, 32 bytes.
  final List<int>? signingKey;

  /// [SpaceBlobError.unknownAuthor] or [SpaceBlobError.signerMismatch].
  final SpaceBlobError? error;
}

class SignerResolver {
  SignerResolver({
    required SpaceApi api,
    required IdentityStore identities,
    required String selfDeviceId,
    required Future<List<int>> Function() selfSigningKey,
  }) : _api = api,
       _identities = identities,
       _self = selfDeviceId.toLowerCase(),
       _selfSigningKey = selfSigningKey;

  final SpaceApi _api;
  final IdentityStore _identities;
  final String _self;
  final Future<List<int>> Function() _selfSigningKey;

  /// Signing keys learned from invite grants (identity id -> key). Checked
  /// before and against every other source.
  final _grantKeys = <String, List<int>>{};

  /// Companion device -> its signing key from a verified device list.
  final _companionKeys = <String, List<int>>{};

  /// Pins the inviter of an opened invite grant (step 1).
  void pinGrant(String identityId, List<int> signingKey) {
    _grantKeys[identityId.toLowerCase()] = List<int>.of(signingKey);
  }

  /// The signing key of [deviceId] (a primary or a companion).
  Future<SignerLookup> resolve(String deviceId) async {
    deviceId = deviceId.toLowerCase();
    if (deviceId == _self) return SignerLookup.found(await _selfSigningKey());
    final cached = _companionKeys[deviceId];
    if (cached != null) return SignerLookup.found(cached);

    final pinned = await _pinnedSigningKey(deviceId);
    final grant = _grantKeys[deviceId];
    if (pinned != null) {
      if (grant != null && !constantTimeEquals(grant, pinned)) {
        return const SignerLookup.failed(SpaceBlobError.signerMismatch);
      }
      return SignerLookup.found(pinned);
    }
    if (grant != null) return SignerLookup.found(grant);

    // Not pinned: a companion is named by its primary's signed list.
    final companion = await _companionKey(deviceId);
    if (companion != null) return companion;
    return _pinFromBundle(deviceId);
  }

  /// [resolve] reduced to the key (null on any failure), the shape
  /// `openSpaceBlobChecked` and `verifySpaceKey` callers want.
  Future<List<int>?> signingKeyOf(String deviceId) async =>
      (await resolve(deviceId)).signingKey;

  Future<List<int>?> _pinnedSigningKey(String deviceId) async {
    final pin = await _identities.pinnedIdentity(deviceId);
    if (pin == null) return null;
    final parts = pin.split('|');
    if (parts.length != 2) return null;
    try {
      final key = base64Decode(parts[1]);
      return key.length == 32 ? key : null;
    } on FormatException {
      return null;
    }
  }

  Future<SignerLookup?> _companionKey(String deviceId) async {
    final Map<String, dynamic>? raw;
    try {
      raw = await _api.deviceList(deviceId);
    } on SpaceApiException {
      return null;
    }
    if (raw == null) return null;
    final primary = (raw['primaryDeviceId'] as String?)?.toLowerCase();
    if (primary == null || primary == deviceId) return null;
    final primaryKey = await resolve(primary);
    if (primaryKey.signingKey == null) return primaryKey;
    try {
      final list = await verifyDeviceList(
        signed: SignedDeviceList(
          raw['payload'] as String,
          raw['signature'] as String,
        ),
        primarySigningKey: base64Encode(primaryKey.signingKey!),
        expectedPrimaryDeviceId: primary,
      );
      for (final d in list.devices) {
        if (d.deviceId == deviceId) {
          final key = base64Decode(d.signingKey);
          _companionKeys[deviceId] = key;
          return SignerLookup.found(key);
        }
      }
    } on DeviceListException {
      return const SignerLookup.failed(SpaceBlobError.signerMismatch);
    } on FormatException {
      return const SignerLookup.failed(SpaceBlobError.signerMismatch);
    }
    return const SignerLookup.failed(SpaceBlobError.unknownAuthor);
  }

  Future<SignerLookup> _pinFromBundle(String deviceId) async {
    final Map<String, dynamic>? bundle;
    try {
      bundle = await _api.keyBundle(deviceId);
    } on SpaceApiException {
      return const SignerLookup.failed(SpaceBlobError.unknownAuthor);
    }
    if (bundle == null) {
      return const SignerLookup.failed(SpaceBlobError.unknownAuthor);
    }
    try {
      await KeyManager.verifyIdentityBundle(bundle);
    } on StateError {
      return const SignerLookup.failed(SpaceBlobError.signerMismatch);
    } on FormatException {
      return const SignerLookup.failed(SpaceBlobError.signerMismatch);
    }
    final fingerprint = '${bundle['identityKey']}|${bundle['signingKey']}';
    // Re-check: a session may have pinned this peer while we fetched.
    final pin = await _identities.pinnedIdentity(deviceId);
    if (pin != null && pin != fingerprint) {
      return const SignerLookup.failed(SpaceBlobError.signerMismatch);
    }
    await _identities.pinIdentity(deviceId, fingerprint);
    return SignerLookup.found(base64Decode(bundle['signingKey'] as String));
  }
}

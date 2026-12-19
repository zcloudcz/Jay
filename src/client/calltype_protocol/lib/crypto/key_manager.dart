import 'dart:convert';
import 'package:cryptography/cryptography.dart';

import '../store/secret_store.dart';
import 'signal_protocol.dart';

/// Manages the device's long-lived cryptographic key material:
/// the identity key pair, the signed pre-key pair, and the batch of
/// one-time pre-key pairs used by peers to initiate X3DH sessions.
///
/// The identity key pair is the root of trust in the Signal Protocol.
/// It is generated once on first launch and persisted in platform-secure
/// storage (Keychain / EncryptedSharedPreferences). Losing this key pair
/// means losing all existing sessions — peers would see a "safety number
/// changed" warning, similar to WhatsApp/Signal.
///
/// Keys are stored as base64-encoded strings in SecureStorage rather than
/// in the SQLite database because:
///   1. SecureStorage is hardware-backed on modern devices (Keystore / SE)
///   2. The keys must survive database resets / re-encryption
///   3. It keeps the attack surface minimal
///
/// PRIVATE halves of the signed pre-key and one-time pre-keys stay here on
/// the device; only the PUBLIC halves are uploaded to the server during
/// registration. When a peer initiates a session, their first message tells
/// us which one-time pre-key they consumed (by keyId) so we can look up the
/// matching private key for our side of the X3DH computation.
class KeyManager {
  KeyManager({required SecretStore secureStorage})
    : _secureStorage = secureStorage;

  final SecretStore _secureStorage;

  /// The device's Ed25519 signing key pair. Besides the signed identity
  /// bundle it signs the device list (multi-device) and a companion's link
  /// consent. Peers pin its public half as part of `peer_identity:<id>`.
  Future<SimpleKeyPair> getSigningKeyPair() async {
    final algorithm = Ed25519();
    var seed = await _secureStorage.read('ct_signing_seed');
    if (seed == null) {
      final generated = await algorithm.newKeyPair();
      seed = base64Encode(await generated.extractPrivateKeyBytes());
      await _secureStorage.write('ct_signing_seed', seed);
    }
    return algorithm.newKeyPairFromSeed(base64Decode(seed));
  }

  static const _syncedIdentitySeedKey = 'ct_identity_signing_seed';

  /// The seed of this device's signing key, for the copy a PRIMARY hands to
  /// its own verified devices (spec 2026-12-17-any-device-management C2).
  /// Never leaves the device any other way.
  Future<List<int>> exportSigningSeed() async =>
      (await getSigningKeyPair()).extractPrivateKeyBytes();

  /// The identity signing key a COMPANION received from another device of
  /// its identity, or null when it has none. WHY a second slot instead of
  /// replacing `ct_signing_seed`: the device's own key keeps signing its
  /// link consent, its key bundle and its space key commitments (peers
  /// verify those against the device list); the copy signs only what the
  /// IDENTITY signs. The caller decides whether the copy is the right one
  /// (IdentitySigningKey compares it with the pinned primary key).
  Future<SimpleKeyPair?> getSyncedIdentitySigningKeyPair() async {
    final seed = await _secureStorage.read(_syncedIdentitySeedKey);
    if (seed == null) return null;
    try {
      final bytes = base64Decode(seed);
      if (bytes.length != 32) return null;
      return Ed25519().newKeyPairFromSeed(bytes);
    } on FormatException {
      return null;
    }
  }

  Future<void> storeSyncedIdentitySigningSeed(List<int> seed) {
    if (seed.length != 32) throw ArgumentError.value(seed.length, 'seed');
    return _secureStorage.write(_syncedIdentitySeedKey, base64Encode(seed));
  }

  /// Unlinked, wiped or linked to another identity: the copy must go.
  ///
  /// The transit key goes FIRST ([sealIdentityKeyInTransit]): a received
  /// key that still waits in the database is then unreadable whatever
  /// happens to the rest of this call or to the rows.
  Future<void> clearSyncedIdentitySigningSeed() async {
    await _secureStorage.delete(_identityKeyTransitKey);
    await _secureStorage.delete(_syncedIdentitySeedKey);
  }

  static const _identityKeyTransitKey = 'ct_identity_key_transit';
  static const _transitPrefix = 'sealed1.';

  /// Seals a received `identity-key` body for its wait in the database
  /// (between the inbox transaction that decrypted it and the check that
  /// moves the seed into the secret store).
  ///
  /// WHY: that wait is a plain SQLite row. The seed would sit there in
  /// clear text at every delivery, stay for as long as a check could not
  /// run (primary not pinned yet), and survive in freed pages after the
  /// row was deleted, where clearing the secret store does not reach. With
  /// a device-local AES-256-GCM key that lives only in the secret store
  /// and is deleted by [clearSyncedIdentitySigningSeed] (so by every
  /// unlink, reset and account deletion, before anything else), whatever
  /// the database still holds is unreadable from then on.
  Future<String> sealIdentityKeyInTransit(String body) async {
    var stored = await _secureStorage.read(_identityKeyTransitKey);
    if (stored == null) {
      final fresh = await AesGcm.with256bits().newSecretKey();
      stored = base64Encode(await fresh.extractBytes());
      await _secureStorage.write(_identityKeyTransitKey, stored);
    }
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(body),
      secretKey: SecretKey(base64Decode(stored)),
    );
    return '$_transitPrefix${base64Encode(box.concatenation())}';
  }

  /// The body [sealIdentityKeyInTransit] sealed, or null when it cannot
  /// be read any more (the transit key was deleted since, or the value is
  /// not a sealed body). The caller drops such a row.
  Future<String?> openIdentityKeyInTransit(String sealed) async {
    if (!sealed.startsWith(_transitPrefix)) return null;
    final stored = await _secureStorage.read(_identityKeyTransitKey);
    if (stored == null) return null;
    try {
      final algorithm = AesGcm.with256bits();
      final box = SecretBox.fromConcatenation(
        base64Decode(sealed.substring(_transitPrefix.length)),
        nonceLength: algorithm.nonceLength,
        macLength: algorithm.macAlgorithm.macLength,
      );
      final clear = await algorithm.decrypt(
        box,
        secretKey: SecretKey(base64Decode(stored)),
      );
      return utf8.decode(clear);
    } on Object {
      // Wrong key (a newer one replaced the deleted one), cut or forged.
      return null;
    }
  }

  Future<Map<String, String>> getSignedIdentityBundle() async {
    final signing = await getSigningKeyPair();
    final identityKey = await getPublicIdentityKey();
    final signedPreKey =
        (await getOrCreateSignedPreKey())['publicKey'] as String;
    final signature = await Ed25519().sign(
      signedIdentityPayload(identityKey, signedPreKey),
      keyPair: signing,
    );
    return {
      'identityKey': identityKey,
      'signedPreKey': signedPreKey,
      'signingKey': base64Encode((await signing.extractPublicKey()).bytes),
      'signature': base64Encode(signature.bytes),
    };
  }

  static List<int> signedIdentityPayload(
    String identityKey,
    String signedPreKey,
  ) => [
    ...utf8.encode('CallType-SignedIdentity-v1\u0000'),
    ...base64Decode(identityKey),
    ...base64Decode(signedPreKey),
  ];

  static Future<void> verifyIdentityBundle(Map<String, dynamic> bundle) async {
    if (bundle['signingKey'] is! String || bundle['signature'] is! String) {
      throw StateError(
        'This contact uses an unsigned legacy identity. Set up a new beta device identity.',
      );
    }
    final identity = base64Decode(bundle['identityKey'] as String);
    final prekey = base64Decode(bundle['signedPreKey'] as String);
    final signing = base64Decode(bundle['signingKey'] as String);
    final signature = base64Decode(bundle['signature'] as String);
    if (identity.length != 32 ||
        prekey.length != 32 ||
        signing.length != 32 ||
        signature.length != 64 ||
        !await Ed25519().verify(
          signedIdentityPayload(
            bundle['identityKey'] as String,
            bundle['signedPreKey'] as String,
          ),
          signature: Signature(
            signature,
            publicKey: SimplePublicKey(signing, type: KeyPairType.ed25519),
          ),
        )) {
      throw StateError('Invalid identity/prekey signature. Session rejected.');
    }
  }

  // Storage keys — prefixed to avoid collisions with other secure values.
  static const _publicKeyKey = 'ct_identity_public_key';
  static const _privateKeyKey = 'ct_identity_private_key';
  static const _signedPreKeyKey = 'ct_signed_prekey';
  static const _oneTimePreKeysKey = 'ct_one_time_prekeys';

  /// How many one-time pre-keys to generate for the initial upload.
  /// Signal recommends ~100: each is consumed by one incoming session
  /// initiation, and a large batch delays the need to replenish.
  static const initialOneTimePreKeyCount = 100;

  /// Returns the existing identity key pair, or generates and persists
  /// a new one if this is the first launch.
  ///
  /// Uses real X25519 key generation via [SignalProtocol.generateKeyPair].
  /// The returned map has 'publicKey' and 'privateKey' as base64 strings
  /// representing a valid X25519 key pair where the public key is the
  /// Curve25519 point derived from the private seed.
  Future<Map<String, String>> getOrCreateIdentityKeyPair() async {
    final existingPublic = await _secureStorage.read(_publicKeyKey);
    final existingPrivate = await _secureStorage.read(_privateKeyKey);

    if (existingPublic != null && existingPrivate != null) {
      return {'publicKey': existingPublic, 'privateKey': existingPrivate};
    }

    // First launch — generate a real X25519 key pair and persist it.
    // This is the ONLY time keys are generated; after this they are
    // loaded from storage on every subsequent app start.
    final keyPair = await SignalProtocol.generateKeyPair();

    await _secureStorage.write(_publicKeyKey, keyPair['publicKey']!);
    await _secureStorage.write(_privateKeyKey, keyPair['privateKey']!);

    return keyPair;
  }

  /// Whether an identity key pair is stored, WITHOUT creating one.
  ///
  /// WHY: every other accessor here is "get or create". A background start
  /// (push wake, spec 2026-12-19-background-sync) that cannot read the
  /// secret store, for example on a locked phone, must stop instead of
  /// silently generating a new identity over the real one.
  Future<bool> hasIdentityKeyPair() async =>
      await _secureStorage.read(_publicKeyKey) != null &&
      await _secureStorage.read(_privateKeyKey) != null;

  /// Convenience method to get just the public identity key (base64).
  ///
  /// Used when registering the device with the server or when a peer
  /// requests our key bundle for X3DH.
  Future<String> getPublicIdentityKey() async {
    final keyPair = await getOrCreateIdentityKeyPair();
    return keyPair['publicKey']!;
  }

  /// Returns the private identity key (base64).
  ///
  /// Needed by the session manager to perform the X3DH DH computations.
  /// Keep the private key in memory only as long as needed — do not
  /// cache it in a field.
  Future<String> getPrivateIdentityKey() async {
    final keyPair = await getOrCreateIdentityKeyPair();
    return keyPair['privateKey']!;
  }

  // -- Signed pre-key ---------------------------------------------------------

  /// Returns the device's signed pre-key pair, generating and persisting
  /// one on first call.
  ///
  /// The signed pre-key doubles as the responder's INITIAL RATCHET KEY in
  /// the Double Ratchet: the session initiator uses our signed pre-key as
  /// the first remote ratchet public key, so we must keep the private half
  /// to perform the first DH ratchet step when their message arrives.
  ///
  /// Returned map: { keyId: int, publicKey: b64, privateKey: b64 }.
  Future<Map<String, dynamic>> getOrCreateSignedPreKey() async {
    final existing = await _secureStorage.read(_signedPreKeyKey);
    if (existing != null) {
      return jsonDecode(existing) as Map<String, dynamic>;
    }

    final keyPair = await SignalProtocol.generateKeyPair();
    final signedPreKey = <String, dynamic>{
      // keyId 1 — only one signed pre-key per device for now. Rotation
      // (periodically replacing the SPK) is a future hardening step.
      'keyId': 1,
      'publicKey': keyPair['publicKey']!,
      'privateKey': keyPair['privateKey']!,
    };

    await _secureStorage.write(_signedPreKeyKey, jsonEncode(signedPreKey));
    return signedPreKey;
  }

  // -- One-time pre-keys ------------------------------------------------------

  /// Returns the batch of one-time pre-key pairs, generating
  /// [initialOneTimePreKeyCount] of them on first call.
  ///
  /// Returned list items: { keyId: int, publicKey: b64, privateKey: b64 }.
  /// The full list (including private halves) is persisted locally; the
  /// caller uploads only keyId + publicKey to the server.
  Future<List<Map<String, dynamic>>> getOrCreateOneTimePreKeys() async {
    final existing = await _secureStorage.read(_oneTimePreKeysKey);
    if (existing != null) {
      return (jsonDecode(existing) as List).cast<Map<String, dynamic>>();
    }

    final preKeys = <Map<String, dynamic>>[];
    for (var i = 0; i < initialOneTimePreKeyCount; i++) {
      final keyPair = await SignalProtocol.generateKeyPair();
      preKeys.add({
        // keyIds start at 1 — keyId 0 is reserved as "no one-time key used".
        'keyId': i + 1,
        'publicKey': keyPair['publicKey']!,
        'privateKey': keyPair['privateKey']!,
      });
    }

    await _secureStorage.write(_oneTimePreKeysKey, jsonEncode(preKeys));
    return preKeys;
  }

  /// Most one-time pre-keys kept locally. Keys a peer fetched but never
  /// used stay here forever otherwise (the server forgets them, we cannot
  /// tell which ones); beyond the cap the OLDEST are dropped, as they are
  /// the least likely to still arrive in a first message.
  static const maxStoredOneTimePreKeys = 1000;

  static const _nextOneTimePreKeyIdKey = 'ct_one_time_prekeys_next_id';

  /// Generates [count] NEW one-time pre-keys for a replenishing upload
  /// (bot-access A6) and persists them with the existing ones. Returns only
  /// the new ones (caller uploads keyId + publicKey).
  ///
  /// WHY a persisted id counter instead of max(existing) + 1: a key the
  /// server handed out and that was later used is deleted here, so the
  /// highest remaining id can be lower than one already issued, and a reused
  /// id would make a pending first message pick the wrong private key.
  Future<List<Map<String, dynamic>>> createOneTimePreKeys(int count) async {
    final existing = await getOrCreateOneTimePreKeys();
    final stored = await _secureStorage.read(_nextOneTimePreKeyIdKey);
    var next =
        int.tryParse(stored ?? '') ??
        existing.fold<int>(
              initialOneTimePreKeyCount,
              (m, k) => (k['keyId'] as int) > m ? k['keyId'] as int : m,
            ) +
            1;
    final created = <Map<String, dynamic>>[];
    for (var i = 0; i < count; i++) {
      final keyPair = await SignalProtocol.generateKeyPair();
      created.add({
        'keyId': next++,
        'publicKey': keyPair['publicKey']!,
        'privateKey': keyPair['privateKey']!,
      });
    }
    var all = [...existing, ...created];
    if (all.length > maxStoredOneTimePreKeys) {
      all = all.sublist(all.length - maxStoredOneTimePreKeys);
    }
    // Counter first: a crash between the writes then skips ids, never reuses.
    await _secureStorage.write(_nextOneTimePreKeyIdKey, '$next');
    await _secureStorage.write(_oneTimePreKeysKey, jsonEncode(all));
    return created;
  }

  /// Consumes the one-time pre-key with the given id: returns its private
  /// key (base64) and DELETES it from storage, or returns null if unknown.
  ///
  /// Deletion is the point of "one-time" keys: a replayed initial message
  /// referencing an already-consumed keyId cannot re-establish the session,
  /// which is X3DH's replay protection.
  Future<String?> consumeOneTimePreKey(int keyId) async {
    final stored = await _secureStorage.read(_oneTimePreKeysKey);
    if (stored == null) return null;

    final preKeys = (jsonDecode(stored) as List).cast<Map<String, dynamic>>();
    final index = preKeys.indexWhere((k) => k['keyId'] == keyId);
    if (index < 0) return null;

    final privateKey = preKeys[index]['privateKey'] as String;
    preKeys.removeAt(index);
    await _secureStorage.write(_oneTimePreKeysKey, jsonEncode(preKeys));

    return privateKey;
  }

  /// Authentication must succeed before deleting a key: forged first
  /// messages must not destroy the key needed for a legitimate retry.
  Future<String?> peekOneTimePreKey(int keyId) async {
    final stored = await _secureStorage.read(_oneTimePreKeysKey);
    if (stored == null) return null;
    for (final item
        in (jsonDecode(stored) as List).cast<Map<String, dynamic>>()) {
      if (item['keyId'] == keyId) return item['privateKey'] as String;
    }
    return null;
  }
}

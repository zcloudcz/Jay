/// Space crypto: key derivation, key commitments, sealed `state` / `canvas`
/// blobs and the invite grant
/// (docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md 5.1-5.3,
/// byte layout in docs/protocol/crypto.md, section "Spaces").
///
/// WHY blobs and not group messages: names, categories and canvases must be
/// readable by a member who joins later with every other member offline. The
/// server therefore stores them, sealed under a key only members hold, and
/// every receiver checks the slot (AAD), the author's signature and the role
/// the server recorded at write time before it replaces what it has.
///
/// WHY key commitments: a key arrives from another member in a `space-key`
/// message. Without a server-stored commitment signed by the device that
/// generated the key, one member could hand another a forged key, and
/// everything sealed with it would be readable by the forger only. A key is
/// used only after [verifySpaceKey] passed.
///
/// Every `CallType-*` string below is a protocol domain separator: never
/// rename one, every existing blob, commitment or invite would stop opening.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';

import '../messaging/canvas.dart';
import '../messaging/space_state.dart';

const _channelKeyDomain = 'CallType-SpaceChannel-v1';
const _blobKeyDomain = 'CallType-SpaceBlob-v1';
const _commitDomain = 'CallType-SpaceKeyCommit-v1';
const _keySigDomain = 'CallType-SpaceKeySig-v1';
const _blobSigDomain = 'CallType-SpaceBlobSig-v1';
const _inviteDomain = 'CallType-SpaceInvite-v1';
const _inviteSecretDomain = 'CallType-SpaceInviteSecret-v1';

/// First element of the blob AAD array. A future blob layout takes a new
/// tag, so an old receiver fails the AEAD instead of misreading it.
const spaceBlobAadTag = 'sb2';

/// Key kinds bound into every blob AAD.
abstract final class SpaceKeyKind {
  /// The space key (space scope only).
  static const space = 's';

  /// An open channel's key, derived from the space key; its epoch is the
  /// SPACE epoch.
  static const open = 'o';

  /// A private channel's own random key; its epoch is the channel's.
  static const private = 'p';

  static const all = {space, open, private};
}

/// Blob kinds (`SpaceBlobs.Kind`).
abstract final class SpaceBlobKind {
  static const state = 'state';
  static const canvas = 'canvas';
  static const all = {state, canvas};
}

/// Ciphertext limit of a slot in bytes (server: 413 above it).
int spaceBlobLimit(String kind) =>
    kind == SpaceBlobKind.canvas ? 256 * 1024 : 64 * 1024;

/// Every space, channel and private key is 32 bytes.
const spaceKeyLength = 32;

const _nonceLength = 12;
const _tagLength = 16;
const _padBlock = 1024;

/// Largest epoch / version a `u32be` (commitment) or the server's `int`
/// column can hold.
const _maxCounter = 0x7fffffff;

final _aes = AesGcm.with256bits();
final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
final _ed25519 = Ed25519();
final _zeros = RegExp(r'^0*$');

class SpaceCryptoException implements Exception {
  const SpaceCryptoException(this.reason);
  final String reason;
  @override
  String toString() => 'SpaceCryptoException: $reason';
}

/// `uuid_bytes` of docs/protocol/devices.md: the 16 bytes of a canonical
/// (lower-case, dashed) UUID. Any other spelling is refused, so two
/// spellings of one id can never derive two keys.
Uint8List spaceUuidBytes(String uuid) {
  if (!isCanonicalSpaceId(uuid)) {
    throw const SpaceCryptoException('bad_id');
  }
  final hex = uuid.replaceAll('-', '');
  return Uint8List.fromList([
    for (var i = 0; i < 32; i += 2)
      int.parse(hex.substring(i, i + 2), radix: 16),
  ]);
}

Uint8List _u32be(int value) {
  if (value < 0 || value > _maxCounter) {
    throw const SpaceCryptoException('bad_epoch');
  }
  return Uint8List(4)..buffer.asByteData().setUint32(0, value);
}

List<int> _domain(String name) => [...utf8.encode(name), 0];

void _checkKey(List<int> key) {
  if (key.length != spaceKeyLength) {
    throw const SpaceCryptoException('bad_key_length');
  }
}

Future<Uint8List> _hkdf32(List<int> ikm, List<int> info) async {
  final key = await _hkdf.deriveKey(
    secretKey: SecretKey(List<int>.of(ikm)),
    nonce: const <int>[],
    info: info,
  );
  return Uint8List.fromList(await key.extractBytes());
}

/// Fresh random 32-byte key for a space or a private channel.
Uint8List newSpaceKey([Random? random]) {
  final rng = random ?? Random.secure();
  return Uint8List.fromList([for (var i = 0; i < 32; i++) rng.nextInt(256)]);
}

/// Key of an OPEN channel: HKDF(spaceKey, info = domain 0x00 uuid(groupId)).
Future<Uint8List> deriveOpenChannelKey({
  required List<int> spaceKey,
  required String groupId,
}) {
  _checkKey(spaceKey);
  return _hkdf32(spaceKey, [
    ..._domain(_channelKeyDomain),
    ...spaceUuidBytes(groupId),
  ]);
}

/// AEAD key of a blob kind under a scope key.
Future<Uint8List> deriveSpaceBlobKey({
  required List<int> scopeKey,
  required String kind,
}) {
  _checkKey(scopeKey);
  if (!SpaceBlobKind.all.contains(kind)) {
    throw const SpaceCryptoException('bad_kind');
  }
  return _hkdf32(scopeKey, [..._domain(_blobKeyDomain), ...utf8.encode(kind)]);
}

List<int> _commitMessage(String spaceId, String scopeId, int epoch) => [
  ..._domain(_commitDomain),
  ...spaceUuidBytes(spaceId),
  ...spaceUuidBytes(scopeId),
  ..._u32be(epoch),
];

/// `commitment = HMAC-SHA256(scopeKey, domain 0x00 uuid(space) uuid(scope)
/// u32be(epoch))`. Synchronous so message decoders can self-check a key
/// without awaiting. The HMAC is keyed by the secret, so the commitment
/// reveals nothing about it.
Uint8List computeSpaceKeyCommitment({
  required List<int> scopeKey,
  required String spaceId,
  required String scopeId,
  required int epoch,
}) {
  _checkKey(scopeKey);
  return Uint8List.fromList(
    hash.Hmac(
      hash.sha256,
      scopeKey,
    ).convert(_commitMessage(spaceId, scopeId, epoch)).bytes,
  );
}

List<int> _keySigMessage(
  String spaceId,
  String scopeId,
  int epoch,
  List<int> commitment,
) => [
  ..._domain(_keySigDomain),
  ...spaceUuidBytes(spaceId),
  ...spaceUuidBytes(scopeId),
  ..._u32be(epoch),
  ...commitment,
];

/// Commitment and the generating device's signature of a random key
/// (`key: {commitment, signature}` in A1, A9, A13, A17).
class SpaceKeyProof {
  const SpaceKeyProof({required this.commitment, required this.signature});
  final Uint8List commitment;
  final Uint8List signature;
}

Future<SpaceKeyProof> commitSpaceKey({
  required List<int> scopeKey,
  required String spaceId,
  required String scopeId,
  required int epoch,
  required SimpleKeyPair signingKey,
}) async {
  final commitment = computeSpaceKeyCommitment(
    scopeKey: scopeKey,
    spaceId: spaceId,
    scopeId: scopeId,
    epoch: epoch,
  );
  final signature = await _ed25519.sign(
    _keySigMessage(spaceId, scopeId, epoch, commitment),
    keyPair: signingKey,
  );
  return SpaceKeyProof(
    commitment: commitment,
    signature: Uint8List.fromList(signature.bytes),
  );
}

/// Whether a key signed in [signerRole] may be the key of the scope
/// (section 2: space key = owner or admin; private channel key = a channel
/// manager, which owner and admins are when they are members).
bool spaceKeySignerRoleAllowed({
  required bool spaceScope,
  required String signerRole,
}) => spaceScope
    ? signerRole == 'owner' || signerRole == 'admin'
    : signerRole == 'owner' || signerRole == 'admin' || signerRole == 'manager';

/// True only when [scopeKey] is THE key the server lists for the scope and
/// epoch: the recomputed commitment matches, the signature verifies with
/// [signerSigningKey] (resolved by the caller, never taken from the server
/// unverified) and, when [signerRole] is given, that role may sign it.
/// Never throws on bad input.
Future<bool> verifySpaceKey({
  required List<int> scopeKey,
  required String spaceId,
  required String scopeId,
  required int epoch,
  required List<int> commitment,
  required List<int> signature,
  required List<int> signerSigningKey,
  String? signerRole,
}) async {
  if (scopeKey.length != spaceKeyLength ||
      commitment.length != 32 ||
      signature.length != 64 ||
      signerSigningKey.length != 32 ||
      epoch < 1) {
    return false;
  }
  if (signerRole != null &&
      !spaceKeySignerRoleAllowed(
        spaceScope: spaceId == scopeId,
        signerRole: signerRole,
      )) {
    return false;
  }
  try {
    final expected = computeSpaceKeyCommitment(
      scopeKey: scopeKey,
      spaceId: spaceId,
      scopeId: scopeId,
      epoch: epoch,
    );
    if (!constantTimeEquals(expected, commitment)) return false;
    return await _ed25519.verify(
      _keySigMessage(spaceId, scopeId, epoch, commitment),
      signature: Signature(
        List<int>.of(signature),
        publicKey: SimplePublicKey(
          List<int>.of(signerSigningKey),
          type: KeyPairType.ed25519,
        ),
      ),
    );
  } on SpaceCryptoException {
    return false;
  }
}

/// Length-independent-time comparison (for MACs and commitments).
bool constantTimeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

// ---------------------------------------------------------------------------
// Blobs
// ---------------------------------------------------------------------------

/// The slot a blob belongs to. Its bytes are the AEAD associated data, so a
/// blob moved to another space, scope, kind, key kind, epoch or version
/// fails to open.
class SpaceBlobAad {
  const SpaceBlobAad({
    required this.spaceId,
    required this.scopeId,
    required this.kind,
    required this.keyKind,
    required this.keyEpoch,
    required this.version,
  });

  final String spaceId;
  final String scopeId;
  final String kind;
  final String keyKind;
  final int keyEpoch;

  /// `baseVersion + 1` of the write that stored this blob.
  final int version;

  bool get isSpaceScope => spaceId == scopeId;

  /// Whether the slot is consistent: canonical ids, known kinds, the space
  /// key kind exactly for the space scope, positive counters.
  bool get isValid =>
      isCanonicalSpaceId(spaceId) &&
      isCanonicalSpaceId(scopeId) &&
      SpaceBlobKind.all.contains(kind) &&
      SpaceKeyKind.all.contains(keyKind) &&
      (keyKind == SpaceKeyKind.space) == isSpaceScope &&
      keyEpoch >= 1 &&
      keyEpoch <= _maxCounter &&
      version >= 1;

  /// UTF-8 of the compact JSON array
  /// `["sb2", spaceId, scopeId, kind, keyKind, keyEpoch, version]`.
  Uint8List bytes() => Uint8List.fromList(
    utf8.encode(
      jsonEncode([
        spaceBlobAadTag,
        spaceId,
        scopeId,
        kind,
        keyKind,
        keyEpoch,
        version,
      ]),
    ),
  );

  @override
  String toString() =>
      'SpaceBlobAad($spaceId/$scopeId/$kind $keyKind$keyEpoch v$version)';
}

class OpenedSpaceBlob {
  const OpenedSpaceBlob({required this.authorDeviceId, required this.content});
  final String authorDeviceId;

  /// Validated content map; parse it with [SpaceState.fromJson],
  /// [ChannelState.fromJson] or [CanvasContent.fromJson] by slot.
  final Map<String, dynamic> content;
}

/// Why a received blob was refused (the stored state stays).
enum SpaceBlobError {
  /// Version lower than the stored one: a replay.
  rollback,

  /// Version equal to the stored one: nothing to do.
  unchanged,

  /// Slot invalid (ids, kind, key kind, counters) or the key is not 32 bytes.
  badSlot,

  /// Ciphertext larger than the slot limit or shorter than nonce + tag.
  oversize,

  /// AEAD failed: wrong key, wrong slot, wrong key kind, epoch or version,
  /// or a changed byte.
  decrypt,

  /// Plaintext is not the v1 envelope.
  badEnvelope,

  /// Plaintext not a multiple of 1024 bytes, or `pad` not only zeros.
  badPadding,

  /// `author` differs from the server's `updatedBy`.
  wrongAuthor,

  /// The server-recorded `authorRole` may not write this kind.
  roleNotAllowed,

  /// No signing key known for the author.
  unknownAuthor,

  /// The author's pinned key differs from the resolved one. Reported by the
  /// signer resolver in calltype_core; listed here so both layers share one
  /// error type.
  signerMismatch,

  /// Signature does not verify.
  badSignature,

  /// Content does not validate for the slot.
  invalidContent,
}

/// Result of [openSpaceBlobChecked]: exactly one of [blob] and [error].
class SpaceBlobOpenResult {
  const SpaceBlobOpenResult.ok(OpenedSpaceBlob this.blob) : error = null;
  const SpaceBlobOpenResult.failed(SpaceBlobError this.error) : blob = null;
  final OpenedSpaceBlob? blob;
  final SpaceBlobError? error;
}

/// Whether a write recorded with [authorRole] may produce a blob of [kind]
/// in the given scope, under the space settings the reader holds.
///
/// `state` of the space: owner, admin. `state` of a channel: a channel
/// manager (the server records `owner`, `admin` or `manager`). `canvas`:
/// owner and admin always, and for a CHANNEL canvas its channel manager
/// (`manager`: the admin of that channel, so `admins` includes it); a human
/// `member` when [canvasEdit] is `members`; a bot when [botsEditCanvas]
/// (arch-canvas-search-ask.md 1.1). The space canvas has no manager: that
/// role there is treated like a member's.
bool spaceBlobWriteAllowed({
  required String kind,
  required bool spaceScope,
  required String authorRole,
  String canvasEdit = 'admins',
  bool botsEditCanvas = false,
}) {
  if (kind == SpaceBlobKind.state) {
    if (spaceScope) return authorRole == 'owner' || authorRole == 'admin';
    return authorRole == 'owner' ||
        authorRole == 'admin' ||
        authorRole == 'manager';
  }
  if (kind == SpaceBlobKind.canvas) {
    switch (authorRole) {
      case 'owner':
      case 'admin':
        return true;
      case 'manager':
        return !spaceScope || canvasEdit == 'members';
      case 'member':
        return canvasEdit == 'members';
      case 'bot':
        return botsEditCanvas;
    }
  }
  return false;
}

/// Validates [content] for the slot of [aad]; null when invalid.
Map<String, dynamic>? _validContent(SpaceBlobAad aad, Object? content) {
  if (content is! Map<String, dynamic>) return null;
  final ok = switch (aad.kind) {
    SpaceBlobKind.state when aad.isSpaceScope =>
      SpaceState.fromJson(content) != null,
    SpaceBlobKind.state => ChannelState.fromJson(content) != null,
    SpaceBlobKind.canvas => CanvasContent.fromJson(content) != null,
    _ => false,
  };
  return ok ? content : null;
}

List<int> _blobSigMessage(Uint8List aad, String canonicalContent) => [
  ..._domain(_blobSigDomain),
  ...aad,
  ...hash.sha256.convert(utf8.encode(canonicalContent)).bytes,
];

Future<SecretKey> _blobKey(List<int> scopeKey, String kind) async =>
    SecretKey(await deriveSpaceBlobKey(scopeKey: scopeKey, kind: kind));

/// Seals [content] for the slot [aad] under [scopeKey], signed by
/// [authorDeviceId]'s [signingKey].
///
/// Throws [SpaceCryptoException] for an invalid slot (`bad_slot`), content
/// a receiver would refuse (`invalid_content`) or a ciphertext over the slot
/// limit (`too_large`), so a writer bug never reaches the server.
///
/// [nonceForVectors] is ONLY for the deterministic test vectors; production
/// callers never pass it (a repeated nonce under one key breaks AES-GCM).
Future<Uint8List> sealSpaceBlob({
  required List<int> scopeKey,
  required SpaceBlobAad aad,
  required Map<String, dynamic> content,
  required String authorDeviceId,
  required SimpleKeyPair signingKey,
  List<int>? nonceForVectors,
}) async {
  if (!aad.isValid) throw const SpaceCryptoException('bad_slot');
  if (!isCanonicalSpaceId(authorDeviceId)) {
    throw const SpaceCryptoException('bad_author');
  }
  _checkKey(scopeKey);
  final canonical = jsonEncode(content);
  // The receiver re-encodes the PARSED content; content that does not
  // survive that round trip unchanged would never verify.
  final reparsed = jsonDecode(canonical);
  if (jsonEncode(reparsed) != canonical ||
      _validContent(aad, reparsed) == null) {
    throw const SpaceCryptoException('invalid_content');
  }
  final aadBytes = aad.bytes();
  final sig = await _ed25519.sign(
    _blobSigMessage(aadBytes, canonical),
    keyPair: signingKey,
  );
  final unpadded = <String, dynamic>{
    'v': 1,
    'author': authorDeviceId,
    'sig': base64Encode(sig.bytes),
    'content': reparsed,
    'pad': '',
  };
  final baseLength = utf8.encode(jsonEncode(unpadded)).length;
  // '0' is one byte, so the pad length in characters is the byte count.
  unpadded['pad'] = '0' * ((_padBlock - baseLength % _padBlock) % _padBlock);
  final plaintext = utf8.encode(jsonEncode(unpadded));

  final nonce = nonceForVectors ?? _aes.newNonce();
  if (nonce.length != _nonceLength) {
    throw const SpaceCryptoException('bad_nonce');
  }
  final box = await _aes.encrypt(
    plaintext,
    secretKey: await _blobKey(scopeKey, aad.kind),
    nonce: nonce,
    aad: aadBytes,
  );
  final out = Uint8List.fromList([
    ...box.nonce,
    ...box.cipherText,
    ...box.mac.bytes,
  ]);
  if (out.length > spaceBlobLimit(aad.kind)) {
    throw const SpaceCryptoException('too_large');
  }
  return out;
}

/// Opens and checks a received blob in the receiver order of section 5.2.
///
/// - [storedVersion]: version stored locally for the slot (0 = none).
/// - [expectedAuthor]: the server's `updatedBy`.
/// - [authorRole]: the server's `authorRole`; when given it must permit
///   the write under [canvasEdit] / [botsEditCanvas].
/// - [signingKeyOf]: resolves the author device's Ed25519 public key
///   (null = unknown author).
Future<SpaceBlobOpenResult> openSpaceBlobChecked({
  required List<int> scopeKey,
  required SpaceBlobAad aad,
  required Uint8List ciphertext,
  required Future<List<int>?> Function(String deviceId) signingKeyOf,
  int storedVersion = 0,
  String? expectedAuthor,
  String? authorRole,
  String canvasEdit = 'admins',
  bool botsEditCanvas = false,
}) async {
  SpaceBlobOpenResult fail(SpaceBlobError e) => SpaceBlobOpenResult.failed(e);

  if (!aad.isValid || scopeKey.length != spaceKeyLength) {
    return fail(SpaceBlobError.badSlot);
  }
  // 1. Rollback / no-op before any crypto work.
  if (aad.version < storedVersion) return fail(SpaceBlobError.rollback);
  if (aad.version == storedVersion) return fail(SpaceBlobError.unchanged);
  if (ciphertext.length > spaceBlobLimit(aad.kind) ||
      ciphertext.length < _nonceLength + _tagLength) {
    return fail(SpaceBlobError.oversize);
  }

  // 2. AEAD with the slot as associated data.
  final aadBytes = aad.bytes();
  late final List<int> plaintext;
  try {
    plaintext = await _aes.decrypt(
      SecretBox(
        ciphertext.sublist(_nonceLength, ciphertext.length - _tagLength),
        nonce: ciphertext.sublist(0, _nonceLength),
        mac: Mac(ciphertext.sublist(ciphertext.length - _tagLength)),
      ),
      secretKey: await _blobKey(scopeKey, aad.kind),
      aad: aadBytes,
    );
  } on SecretBoxAuthenticationError {
    return fail(SpaceBlobError.decrypt);
  }

  if (plaintext.length % _padBlock != 0) return fail(SpaceBlobError.badPadding);
  Object? envelope;
  try {
    envelope = jsonDecode(utf8.decode(plaintext));
  } on FormatException {
    return fail(SpaceBlobError.badEnvelope);
  }
  if (envelope is! Map<String, dynamic> || envelope['v'] != 1) {
    return fail(SpaceBlobError.badEnvelope);
  }
  final author = envelope['author'];
  final sigText = envelope['sig'];
  final content = envelope['content'];
  final pad = envelope['pad'];
  if (!isCanonicalSpaceId(author) || sigText is! String || content is! Map) {
    return fail(SpaceBlobError.badEnvelope);
  }
  if (pad is! String || !_zeros.hasMatch(pad)) {
    return fail(SpaceBlobError.badPadding);
  }
  late final List<int> sig;
  try {
    sig = base64Decode(sigText);
  } on FormatException {
    return fail(SpaceBlobError.badEnvelope);
  }
  if (sig.length != 64) return fail(SpaceBlobError.badEnvelope);

  // 3. Author, role, signature.
  if (expectedAuthor != null && expectedAuthor != author) {
    return fail(SpaceBlobError.wrongAuthor);
  }
  if (authorRole != null &&
      !spaceBlobWriteAllowed(
        kind: aad.kind,
        spaceScope: aad.isSpaceScope,
        authorRole: authorRole,
        canvasEdit: canvasEdit,
        botsEditCanvas: botsEditCanvas,
      )) {
    return fail(SpaceBlobError.roleNotAllowed);
  }
  final key = await signingKeyOf(author as String);
  if (key == null || key.length != 32) {
    return fail(SpaceBlobError.unknownAuthor);
  }
  // WHY guarded: decoded JSON can hold values jsonEncode refuses (`1e999`
  // decodes to infinity). Throwing here would abort a whole refresh on one
  // bad slot; it is a structured refusal like any other.
  final String canonical;
  try {
    canonical = jsonEncode(content);
  } on JsonUnsupportedObjectError {
    return fail(SpaceBlobError.invalidContent);
  }
  final valid = await _ed25519.verify(
    _blobSigMessage(aadBytes, canonical),
    signature: Signature(
      sig,
      publicKey: SimplePublicKey(List<int>.of(key), type: KeyPairType.ed25519),
    ),
  );
  if (!valid) return fail(SpaceBlobError.badSignature);

  // 4. Content.
  final validContent = _validContent(aad, content);
  if (validContent == null) return fail(SpaceBlobError.invalidContent);
  return SpaceBlobOpenResult.ok(
    OpenedSpaceBlob(authorDeviceId: author, content: validContent),
  );
}

/// [openSpaceBlobChecked] without the reason: null on any refusal.
Future<OpenedSpaceBlob?> openSpaceBlob({
  required List<int> scopeKey,
  required SpaceBlobAad aad,
  required Uint8List ciphertext,
  required Future<List<int>?> Function(String deviceId) signingKeyOf,
  int storedVersion = 0,
  String? expectedAuthor,
  String? authorRole,
  String canvasEdit = 'admins',
  bool botsEditCanvas = false,
}) async => (await openSpaceBlobChecked(
  scopeKey: scopeKey,
  aad: aad,
  ciphertext: ciphertext,
  signingKeyOf: signingKeyOf,
  storedVersion: storedVersion,
  expectedAuthor: expectedAuthor,
  authorRole: authorRole,
  canvasEdit: canvasEdit,
  botsEditCanvas: botsEditCanvas,
)).blob;

// ---------------------------------------------------------------------------
// Invite grant
// ---------------------------------------------------------------------------

/// Length of a link secret in bytes.
const spaceInviteSecretLength = 32;

/// Plaintext size of a grant: the grant is padded to exactly this.
const _grantLength = 256;

/// `nonce || ct || tag` of a padded grant (the server column allows 320).
const spaceInviteWrappedLength = _nonceLength + _grantLength + _tagLength;

Future<Uint8List> _inviteKey(List<int> secret, String label) {
  if (secret.length != spaceInviteSecretLength) {
    throw const SpaceCryptoException('bad_secret');
  }
  return _hkdf32(secret, [..._domain(_inviteDomain), ...utf8.encode(label)]);
}

/// `authToken = HKDF(secret, info = "CallType-SpaceInvite-v1" 0x00 "auth")`.
/// Sent to the server to use an invite; the server stores only its hash.
Future<Uint8List> deriveInviteAuthToken(List<int> secret) =>
    _inviteKey(secret, 'auth');

/// `wrapKey = HKDF(secret, info = "CallType-SpaceInvite-v1" 0x00 "wrap")`.
/// Never leaves the device.
Future<Uint8List> deriveInviteWrapKey(List<int> secret) =>
    _inviteKey(secret, 'wrap');

/// The link secret of an invite the IDENTITY created, from the identity
/// signing seed and the invite id:
/// `HKDF(seed, info = "CallType-SpaceInviteSecret-v1" 0x00 inviteId bytes)`.
///
/// WHY derived instead of random (spec 2026-12-17-any-device-management,
/// review 12): a random secret exists only on the device that made the
/// link, so no other device of the identity could show the link again or
/// re-wrap it after a key rotation, and an invite went stale whenever
/// another device rotated while the creating one was away. The identity
/// seed is on every verified own device already (C2), so each of them
/// computes the same secret and nothing new has to be synced, stored or
/// taken back. HKDF is one way: a joiner who holds the link learns nothing
/// about the seed or about the secret of another invite. The label is not
/// used anywhere else, so this output can never be a signature key.
Future<Uint8List> deriveInviteSecret({
  required List<int> identitySeed,
  required String inviteId,
}) async {
  if (identitySeed.length != 32) {
    throw const SpaceCryptoException('bad_secret');
  }
  return _hkdf32(identitySeed, [
    ..._domain(_inviteSecretDomain),
    ...spaceUuidBytes(inviteId),
  ]);
}

/// `SHA-256("CallType-SpaceInvite-v1" 0x00 authToken)`, the
/// `authTokenHash` of A14 (the server computes the same on preview/join).
Uint8List inviteAuthTokenHash(List<int> authToken) => Uint8List.fromList(
  hash.sha256.convert([..._domain(_inviteDomain), ...authToken]).bytes,
);

/// What an invite link carries besides access: the current space key and
/// the inviter's signing key, authenticated by the link secret (the joiner's
/// only trust root).
class SpaceInviteGrant {
  const SpaceInviteGrant({
    required this.spaceKey,
    required this.inviterId,
    required this.inviterSigningKey,
  });

  final Uint8List spaceKey;

  /// Identity (primary device) id of the inviter.
  final String inviterId;

  /// The inviter's Ed25519 public key (32 bytes).
  final Uint8List inviterSigningKey;
}

List<int> _grantAad(String spaceId, int keyEpoch) =>
    utf8.encode('$spaceId|$keyEpoch');

/// `wrappedKey` of A14 / A15 / A17: the grant padded to 256 bytes, sealed
/// with the link's wrap key, AAD = `spaceId "|" keyEpoch`.
///
/// [nonceForVectors] is ONLY for the deterministic test vectors.
Future<Uint8List> wrapInviteGrant({
  required List<int> secret,
  required String spaceId,
  required int keyEpoch,
  required SpaceInviteGrant grant,
  List<int>? nonceForVectors,
}) async {
  if (!isCanonicalSpaceId(spaceId) ||
      !isCanonicalSpaceId(grant.inviterId) ||
      keyEpoch < 1 ||
      grant.inviterSigningKey.length != 32) {
    throw const SpaceCryptoException('bad_grant');
  }
  _checkKey(grant.spaceKey);
  final json = <String, dynamic>{
    'v': 1,
    'key': base64Encode(grant.spaceKey),
    'inviter': grant.inviterId,
    'inviterSigKey': base64Encode(grant.inviterSigningKey),
    'pad': '',
  };
  final base = utf8.encode(jsonEncode(json)).length;
  json['pad'] = '0' * (_grantLength - base);
  final plaintext = utf8.encode(jsonEncode(json));
  final nonce = nonceForVectors ?? _aes.newNonce();
  if (nonce.length != _nonceLength) {
    throw const SpaceCryptoException('bad_nonce');
  }
  final box = await _aes.encrypt(
    plaintext,
    secretKey: SecretKey(await deriveInviteWrapKey(secret)),
    nonce: nonce,
    aad: _grantAad(spaceId, keyEpoch),
  );
  return Uint8List.fromList([
    ...box.nonce,
    ...box.cipherText,
    ...box.mac.bytes,
  ]);
}

/// Opens a wrapped grant; null on ANY failure (wrong secret, other space or
/// epoch, tampering, malformed grant).
Future<SpaceInviteGrant?> unwrapInviteGrant({
  required List<int> secret,
  required String spaceId,
  required int keyEpoch,
  required List<int> wrappedKey,
}) async {
  if (secret.length != spaceInviteSecretLength ||
      wrappedKey.length != spaceInviteWrappedLength) {
    return null;
  }
  try {
    final plaintext = await _aes.decrypt(
      SecretBox(
        wrappedKey.sublist(_nonceLength, wrappedKey.length - _tagLength),
        nonce: wrappedKey.sublist(0, _nonceLength),
        mac: Mac(wrappedKey.sublist(wrappedKey.length - _tagLength)),
      ),
      secretKey: SecretKey(await deriveInviteWrapKey(secret)),
      aad: _grantAad(spaceId, keyEpoch),
    );
    if (plaintext.length != _grantLength) return null;
    final json = jsonDecode(utf8.decode(plaintext));
    if (json is! Map || json['v'] != 1) return null;
    final key = base64Decode(json['key'] as String);
    final inviter = json['inviter'];
    final sigKey = base64Decode(json['inviterSigKey'] as String);
    final pad = json['pad'];
    if (key.length != spaceKeyLength ||
        sigKey.length != 32 ||
        !isCanonicalSpaceId(inviter) ||
        pad is! String ||
        !_zeros.hasMatch(pad)) {
      return null;
    }
    return SpaceInviteGrant(
      spaceKey: Uint8List.fromList(key),
      inviterId: inviter as String,
      inviterSigningKey: Uint8List.fromList(sigKey),
    );
  } on SecretBoxAuthenticationError {
    return null;
  } on FormatException {
    return null;
  } on TypeError {
    return null;
  }
}

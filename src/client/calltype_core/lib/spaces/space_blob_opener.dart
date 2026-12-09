// ---------------------------------------------------------------------------
// space_blob_opener.dart - the receiver checks of section 5.2 in one place
// ---------------------------------------------------------------------------
// Used by SpaceService (state blobs, rotation) and CanvasReader (canvas), so
// the app and the bots apply exactly the same rules: rollback refused, AEAD
// with the slot as AAD, author = the server's updatedBy, the server-recorded
// role may write the kind, signature with an AUTHENTICATED signing key
// (SignerResolver), valid content.
// ---------------------------------------------------------------------------

import 'package:calltype_protocol/crypto/space_crypto.dart';

import 'signer_resolver.dart';
import 'space_api.dart';
import 'space_key_store.dart';

/// Result of [SpaceBlobOpener.open]: a blob, a refusal, or a missing key.
class BlobOpenOutcome {
  const BlobOpenOutcome.ok(OpenedSpaceBlob this.blob)
    : error = null,
      missingKey = false;
  const BlobOpenOutcome.failed(SpaceBlobError this.error)
    : blob = null,
      missingKey = false;
  const BlobOpenOutcome.noKey() : blob = null, error = null, missingKey = true;

  final OpenedSpaceBlob? blob;
  final SpaceBlobError? error;

  /// This device lacks the verified key of the blob's key kind and epoch:
  /// ask for it (`requestMissingKeys`) and retry later.
  final bool missingKey;
}

class SpaceBlobOpener {
  SpaceBlobOpener({required SpaceKeyRing keys, required SignerResolver signers})
    : _keys = keys,
      _signers = signers;

  final SpaceKeyRing _keys;
  final SignerResolver _signers;

  /// Opens [blob] of the slot (spaceId, scopeId, kind).
  ///
  /// [storedVersion] / [storedKeyEpoch]: what this device holds for the slot
  /// (0 = nothing). [scopeKey] is the server's KeyDto of the scope (the space
  /// key for `s`, the private channel key for `p`), used only for the
  /// re-seal rule below.
  Future<BlobOpenOutcome> open({
    required String spaceId,
    required String scopeId,
    required String kind,
    required BlobDto blob,
    required SpaceSettings settings,
    int storedVersion = 0,
    int storedKeyEpoch = 0,
    KeyDto? scopeKey,
  }) async {
    final aad = SpaceBlobAad(
      spaceId: spaceId,
      scopeId: scopeId,
      kind: kind,
      keyKind: blob.keyKind,
      keyEpoch: blob.keyEpoch,
      version: blob.version,
    );
    if (!aad.isValid) {
      return const BlobOpenOutcome.failed(SpaceBlobError.badSlot);
    }
    if (blob.version < storedVersion) {
      return const BlobOpenOutcome.failed(SpaceBlobError.rollback);
    }
    if (blob.version == storedVersion) {
      return const BlobOpenOutcome.failed(SpaceBlobError.unchanged);
    }
    final key = await _keys.slotKey(
      spaceId: spaceId,
      scopeId: scopeId,
      keyKind: blob.keyKind,
      keyEpoch: blob.keyEpoch,
    );
    if (key == null) return const BlobOpenOutcome.noKey();

    // Resolve the server-named author first so a pin conflict is reported
    // as signerMismatch instead of a generic unknown author.
    final signer = await _signers.resolve(blob.updatedBy);
    if (signer.error == SpaceBlobError.signerMismatch) {
      return const BlobOpenOutcome.failed(SpaceBlobError.signerMismatch);
    }
    Future<List<int>?> signingKeyOf(String deviceId) async =>
        deviceId == blob.updatedBy ? signer.signingKey : null;

    Future<SpaceBlobOpenResult> attempt(String? role) => openSpaceBlobChecked(
      scopeKey: key,
      aad: aad,
      ciphertext: blob.ciphertext,
      signingKeyOf: signingKeyOf,
      storedVersion: storedVersion,
      expectedAuthor: blob.updatedBy,
      authorRole: role,
      canvasEdit: settings.canvasEdit,
      botsEditCanvas: settings.botsEditCanvas,
    );

    var result = await attempt(blob.authorRole);
    if (result.error == SpaceBlobError.roleNotAllowed &&
        _isRotationReseal(blob, kind, storedKeyEpoch, scopeKey)) {
      result = await attempt(null);
    }
    final opened = result.blob;
    return opened != null
        ? BlobOpenOutcome.ok(opened)
        : BlobOpenOutcome.failed(result.error!);
  }

  /// The S05 open point (arch-spaces-channels.md "As built (S05)"): a plain
  /// channel manager re-seals the canvas during a private channel rotation
  /// and the server honestly records `manager`, which `canvasEdit = admins`
  /// does not allow. Such a blob is accepted as a re-seal when it is under a
  /// NEWER key epoch than the stored one and its author is the device that
  /// signed that epoch's key (so it is the rotator, not an editor).
  static bool _isRotationReseal(
    BlobDto blob,
    String kind,
    int storedKeyEpoch,
    KeyDto? scopeKey,
  ) =>
      kind == SpaceBlobKind.canvas &&
      blob.authorRole == 'manager' &&
      scopeKey != null &&
      blob.keyKind != SpaceKeyKind.open &&
      scopeKey.epoch == blob.keyEpoch &&
      blob.keyEpoch > storedKeyEpoch &&
      scopeKey.signer == blob.updatedBy;
}

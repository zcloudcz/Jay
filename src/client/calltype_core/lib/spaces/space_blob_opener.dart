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
  /// [storedVersion]: what this device holds for the slot (0 = nothing).
  ///
  /// The recorded author role is checked against the slot and the space
  /// settings with no exception. A channel canvas re-sealed by a plain
  /// channel manager (rotation, visibility change) is recorded as `manager`,
  /// a role that may write its channel's canvas under either `canvasEdit`
  /// setting (owner decision 2026-12-11), so the former "re-seal by the key
  /// signer" exception is gone.
  Future<BlobOpenOutcome> open({
    required String spaceId,
    required String scopeId,
    required String kind,
    required BlobDto blob,
    required SpaceSettings settings,
    int storedVersion = 0,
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

    final result = await openSpaceBlobChecked(
      scopeKey: key,
      aad: aad,
      ciphertext: blob.ciphertext,
      signingKeyOf: signingKeyOf,
      storedVersion: storedVersion,
      expectedAuthor: blob.updatedBy,
      authorRole: blob.authorRole,
      canvasEdit: settings.canvasEdit,
      botsEditCanvas: settings.botsEditCanvas,
    );
    final opened = result.blob;
    return opened != null
        ? BlobOpenOutcome.ok(opened)
        : BlobOpenOutcome.failed(result.error!);
  }
}

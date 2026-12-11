import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype_protocol/crypto/space_crypto.dart';
import 'package:calltype_protocol/messaging/canvas.dart';
import 'package:calltype_protocol/messaging/space_state.dart';
import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:test/test.dart';

const spaceId = '6d0c0000-0000-4000-8000-000000000001';
const openId = '91aa0000-0000-4000-8000-000000000002';
const privateId = 'b7e20000-0000-4000-8000-000000000003';
const author = '8a1d0000-0000-4000-8000-000000000004';
const stranger = 'c0de0000-0000-4000-8000-000000000005';

List<int> key(int fill) => List<int>.filled(32, fill);

SpaceBlobAad aadOf({
  String space = spaceId,
  String scope = spaceId,
  String kind = SpaceBlobKind.state,
  String keyKind = SpaceKeyKind.space,
  int epoch = 1,
  int version = 1,
}) => SpaceBlobAad(
  spaceId: space,
  scopeId: scope,
  kind: kind,
  keyKind: keyKind,
  keyEpoch: epoch,
  version: version,
);

/// The receiver side of 5.2 written independently of the implementation:
/// raw AES-GCM under the derived blob key, used to build blobs the sealer
/// would never produce (bad padding, bad envelope, invalid content).
Future<Uint8List> rawBlob(
  List<int> scopeKey,
  SpaceBlobAad aad,
  List<int> plaintext,
) async {
  final box = await AesGcm.with256bits().encrypt(
    plaintext,
    secretKey: SecretKey(
      await deriveSpaceBlobKey(scopeKey: scopeKey, kind: aad.kind),
    ),
    nonce: List<int>.filled(12, 7),
    aad: aad.bytes(),
  );
  return Uint8List.fromList([
    ...box.nonce,
    ...box.cipherText,
    ...box.mac.bytes,
  ]);
}

Future<String> signContent(
  SimpleKeyPair signing,
  SpaceBlobAad aad,
  Object? content,
) async {
  final sig = await Ed25519().sign([
    ...utf8.encode('CallType-SpaceBlobSig-v1'),
    0,
    ...aad.bytes(),
    ...hash.sha256.convert(utf8.encode(jsonEncode(content))).bytes,
  ], keyPair: signing);
  return base64Encode(sig.bytes);
}

List<int> padded(Map<String, dynamic> envelope) {
  final base = utf8.encode(jsonEncode({...envelope, 'pad': ''})).length;
  return utf8.encode(
    jsonEncode({...envelope, 'pad': '0' * ((1024 - base % 1024) % 1024)}),
  );
}

void main() {
  late SimpleKeyPair signing;
  late List<int> signingPub;
  late SimpleKeyPair other;
  late List<int> otherPub;

  setUpAll(() async {
    signing = await Ed25519().newKeyPairFromSeed(key(1));
    signingPub = (await signing.extractPublicKey()).bytes;
    other = await Ed25519().newKeyPairFromSeed(key(2));
    otherPub = (await other.extractPublicKey()).bytes;
  });

  Future<List<int>?> keyOf(String id) async => id == author ? signingPub : null;

  final spaceState = SpaceState(
    name: 'Jay',
    categories: const [SpaceCategory(id: 'c1', name: 'Eng')],
    order: [SpaceOrderEntry(id: openId, category: 'c1')],
  ).toJson();

  group('derivation', () {
    test('open channel key depends on space key and group id', () async {
      final a = await deriveOpenChannelKey(spaceKey: key(9), groupId: openId);
      final b = await deriveOpenChannelKey(
        spaceKey: key(9),
        groupId: privateId,
      );
      final c = await deriveOpenChannelKey(spaceKey: key(8), groupId: openId);
      expect(a, hasLength(32));
      expect(a, isNot(b));
      expect(a, isNot(c));
      expect(a, isNot(key(9)));
    });

    test('blob keys differ per kind; bad input is refused', () async {
      final state = await deriveSpaceBlobKey(scopeKey: key(9), kind: 'state');
      final canvas = await deriveSpaceBlobKey(scopeKey: key(9), kind: 'canvas');
      expect(state, isNot(canvas));
      expect(
        () => deriveSpaceBlobKey(scopeKey: key(9), kind: 'topic'),
        throwsA(isA<SpaceCryptoException>()),
      );
      expect(
        () => deriveSpaceBlobKey(scopeKey: List.filled(31, 0), kind: 'state'),
        throwsA(isA<SpaceCryptoException>()),
      );
      // One id, one spelling: an upper-case id derives nothing.
      expect(
        () => deriveOpenChannelKey(
          spaceKey: key(9),
          groupId: openId.toUpperCase(),
        ),
        throwsA(isA<SpaceCryptoException>()),
      );
    });

    test('newSpaceKey is 32 random bytes', () {
      expect(newSpaceKey(), hasLength(32));
      expect(newSpaceKey(), isNot(newSpaceKey()));
    });
  });

  group('commitment and key signature', () {
    Future<bool> verify({
      List<int>? scopeKey,
      String scope = spaceId,
      int epoch = 2,
      List<int>? commitment,
      List<int>? signature,
      List<int>? signer,
      String? role,
      required SpaceKeyProof proof,
    }) => verifySpaceKey(
      scopeKey: scopeKey ?? key(5),
      spaceId: spaceId,
      scopeId: scope,
      epoch: epoch,
      commitment: commitment ?? proof.commitment,
      signature: signature ?? proof.signature,
      signerSigningKey: signer ?? signingPub,
      signerRole: role,
    );

    test('round trip and every refusal', () async {
      final proof = await commitSpaceKey(
        scopeKey: key(5),
        spaceId: spaceId,
        scopeId: spaceId,
        epoch: 2,
        signingKey: signing,
      );
      expect(proof.commitment, hasLength(32));
      expect(proof.signature, hasLength(64));
      expect(await verify(proof: proof), isTrue);
      expect(await verify(proof: proof, role: 'owner'), isTrue);
      expect(await verify(proof: proof, role: 'admin'), isTrue);
      // Wrong key, epoch, scope.
      expect(await verify(proof: proof, scopeKey: key(6)), isFalse);
      expect(await verify(proof: proof, epoch: 3), isFalse);
      expect(await verify(proof: proof, scope: privateId), isFalse);
      // Wrong commitment, signature, signer.
      final bent = List<int>.of(proof.commitment)..[0] ^= 1;
      expect(await verify(proof: proof, commitment: bent), isFalse);
      final badSig = List<int>.of(proof.signature)..[5] ^= 1;
      expect(await verify(proof: proof, signature: badSig), isFalse);
      expect(await verify(proof: proof, signer: otherPub), isFalse);
      // A member or a channel manager may not sign a SPACE key.
      expect(await verify(proof: proof, role: 'member'), isFalse);
      expect(await verify(proof: proof, role: 'manager'), isFalse);
      // Malformed lengths never throw.
      expect(await verify(proof: proof, scopeKey: List.filled(16, 0)), isFalse);
      expect(
        await verify(proof: proof, signature: List.filled(10, 0)),
        isFalse,
      );
      expect(await verify(proof: proof, epoch: 0), isFalse);
    });

    test('a channel manager may sign a private channel key', () async {
      final proof = await commitSpaceKey(
        scopeKey: key(5),
        spaceId: spaceId,
        scopeId: privateId,
        epoch: 1,
        signingKey: signing,
      );
      Future<bool> as(String role) => verifySpaceKey(
        scopeKey: key(5),
        spaceId: spaceId,
        scopeId: privateId,
        epoch: 1,
        commitment: proof.commitment,
        signature: proof.signature,
        signerSigningKey: signingPub,
        signerRole: role,
      );
      expect(await as('manager'), isTrue);
      expect(await as('admin'), isTrue);
      expect(await as('member'), isFalse);
      expect(await as('bot'), isFalse);
    });

    test('commitment equals an independent HMAC computation', () {
      final expected = hash.Hmac(hash.sha256, key(5)).convert([
        ...utf8.encode('CallType-SpaceKeyCommit-v1'),
        0,
        ...[0x6d, 0x0c, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1],
        ...[0xb7, 0xe2, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 3],
        0, 0, 1, 2, // u32be(258)
      ]).bytes;
      expect(
        computeSpaceKeyCommitment(
          scopeKey: key(5),
          spaceId: spaceId,
          scopeId: privateId,
          epoch: 258,
        ),
        expected,
      );
    });
  });

  group('blob', () {
    Future<Uint8List> seal(
      SpaceBlobAad aad,
      Map<String, dynamic> content, {
      List<int>? scopeKey,
    }) => sealSpaceBlob(
      scopeKey: scopeKey ?? key(3),
      aad: aad,
      content: content,
      authorDeviceId: author,
      signingKey: signing,
    );

    Future<SpaceBlobError?> openError(
      SpaceBlobAad aad,
      Uint8List ciphertext, {
      List<int>? scopeKey,
      int stored = 0,
      String? expectedAuthor = author,
      String? role = 'owner',
      String canvasEdit = 'admins',
      bool botsEditCanvas = false,
      Future<List<int>?> Function(String)? signer,
    }) async => (await openSpaceBlobChecked(
      scopeKey: scopeKey ?? key(3),
      aad: aad,
      ciphertext: ciphertext,
      signingKeyOf: signer ?? keyOf,
      storedVersion: stored,
      expectedAuthor: expectedAuthor,
      authorRole: role,
      canvasEdit: canvasEdit,
      botsEditCanvas: botsEditCanvas,
    )).error;

    test('round trip of every slot kind; plaintext padded to 1 KiB', () async {
      final space = aadOf(version: 4, epoch: 2);
      final c1 = await seal(space, spaceState);
      expect((c1.length - 28) % 1024, 0);
      final opened = await openSpaceBlob(
        scopeKey: key(3),
        aad: space,
        ciphertext: c1,
        signingKeyOf: keyOf,
        storedVersion: 3,
        expectedAuthor: author,
        authorRole: 'admin',
      );
      expect(opened!.authorDeviceId, author);
      expect(
        SpaceState.fromJson(opened.content),
        SpaceState.fromJson(spaceState),
      );

      final channel = aadOf(scope: openId, keyKind: SpaceKeyKind.open);
      final channelContent = const ChannelState(name: 'board').toJson();
      expect(
        await openError(
          channel,
          await seal(channel, channelContent),
          role: 'manager',
        ),
        isNull,
      );

      final canvas = aadOf(
        scope: privateId,
        kind: SpaceBlobKind.canvas,
        keyKind: SpaceKeyKind.private,
      );
      final canvasContent = CanvasContent(
        text: 'Cíl: "ship" \\ \n',
        editedAt: 1,
        editor: author,
      ).toJson();
      expect(
        await openError(canvas, await seal(canvas, canvasContent)),
        isNull,
      );
    });

    test('opens only with the scope key (AC-F1)', () async {
      final canvas = aadOf(
        scope: privateId,
        kind: SpaceBlobKind.canvas,
        keyKind: SpaceKeyKind.private,
      );
      final sealed = await seal(
        canvas,
        CanvasContent(
          text: 'secret plan',
          editedAt: 1,
          editor: author,
        ).toJson(),
      );
      expect(
        utf8.decode(sealed, allowMalformed: true),
        isNot(contains('secret plan')),
      );
      expect(
        await openError(canvas, sealed, scopeKey: key(4)),
        SpaceBlobError.decrypt,
      );
      // The space key is not the private channel key either.
      expect(
        await openError(canvas, sealed, scopeKey: key(9)),
        SpaceBlobError.decrypt,
      );
    });

    test('a moved blob fails: slot, kind, key kind, epoch, version', () async {
      final aad = aadOf(
        scope: openId,
        keyKind: SpaceKeyKind.open,
        epoch: 2,
        version: 3,
      );
      final sealed = await seal(aad, const ChannelState(name: 'x').toJson());
      final moved = <SpaceBlobAad>[
        aadOf(
          scope: privateId,
          keyKind: SpaceKeyKind.open,
          epoch: 2,
          version: 3,
        ),
        aadOf(
          space: stranger,
          scope: openId,
          keyKind: SpaceKeyKind.open,
          epoch: 2,
          version: 3,
        ),
        aadOf(
          scope: openId,
          kind: SpaceBlobKind.canvas,
          keyKind: SpaceKeyKind.open,
          epoch: 2,
          version: 3,
        ),
        aadOf(
          scope: openId,
          keyKind: SpaceKeyKind.private,
          epoch: 2,
          version: 3,
        ),
        aadOf(scope: openId, keyKind: SpaceKeyKind.open, epoch: 3, version: 3),
        aadOf(scope: openId, keyKind: SpaceKeyKind.open, epoch: 2, version: 4),
      ];
      for (final m in moved) {
        expect(
          await openError(m, sealed, role: 'manager'),
          SpaceBlobError.decrypt,
          reason: '$m',
        );
      }
    });

    test('rollback, unchanged, changed byte, oversize', () async {
      final aad = aadOf(version: 5);
      final sealed = await seal(aad, spaceState);
      expect(await openError(aad, sealed, stored: 6), SpaceBlobError.rollback);
      expect(await openError(aad, sealed, stored: 5), SpaceBlobError.unchanged);
      expect(await openError(aad, sealed, stored: 4), isNull);
      for (final i in [0, 20, sealed.length - 1]) {
        final bent = Uint8List.fromList(sealed)..[i] ^= 1;
        expect(await openError(aad, bent), SpaceBlobError.decrypt);
      }
      expect(
        await openError(aad, Uint8List(64 * 1024 + 1)),
        SpaceBlobError.oversize,
      );
      expect(await openError(aad, Uint8List(27)), SpaceBlobError.oversize);
    });

    test('invalid slots are refused on both sides', () async {
      // The space key kind only for the space scope, and only there.
      final bad = [
        aadOf(keyKind: SpaceKeyKind.open),
        aadOf(scope: openId, keyKind: SpaceKeyKind.space),
        aadOf(kind: 'topic'),
        aadOf(epoch: 0),
        aadOf(version: 0),
        aadOf(space: spaceId.toUpperCase(), scope: spaceId.toUpperCase()),
      ];
      for (final aad in bad) {
        expect(
          () => seal(aad, spaceState),
          throwsA(isA<SpaceCryptoException>()),
        );
        expect(await openError(aad, Uint8List(100)), SpaceBlobError.badSlot);
      }
    });

    test('wrong author, unknown author, bad signature', () async {
      final aad = aadOf();
      final sealed = await seal(aad, spaceState);
      expect(
        await openError(aad, sealed, expectedAuthor: stranger),
        SpaceBlobError.wrongAuthor,
      );
      expect(
        await openError(aad, sealed, signer: (_) async => null),
        SpaceBlobError.unknownAuthor,
      );
      expect(
        await openError(aad, sealed, signer: (_) async => otherPub),
        SpaceBlobError.badSignature,
      );
      // A blob signed by another key under the right author id.
      final forged = await rawBlob(
        key(3),
        aad,
        padded({
          'v': 1,
          'author': author,
          'sig': await signContent(other, aad, spaceState),
          'content': spaceState,
        }),
      );
      expect(await openError(aad, forged), SpaceBlobError.badSignature);
      // Signature over another slot does not carry over.
      final otherSlot = await rawBlob(
        key(3),
        aad,
        padded({
          'v': 1,
          'author': author,
          'sig': await signContent(signing, aadOf(version: 2), spaceState),
          'content': spaceState,
        }),
      );
      expect(await openError(aad, otherSlot), SpaceBlobError.badSignature);
    });

    test('author role checked against the slot (AC-A5)', () async {
      final space = aadOf();
      final s = await seal(space, spaceState);
      expect(
        await openError(space, s, role: 'member'),
        SpaceBlobError.roleNotAllowed,
      );
      expect(
        await openError(space, s, role: 'manager'),
        SpaceBlobError.roleNotAllowed,
      );
      expect(
        await openError(space, s, role: 'bot'),
        SpaceBlobError.roleNotAllowed,
      );

      final channel = aadOf(scope: openId, keyKind: SpaceKeyKind.open);
      final c = await seal(channel, const ChannelState(name: 'a').toJson());
      expect(
        await openError(channel, c, role: 'member'),
        SpaceBlobError.roleNotAllowed,
      );

      final canvasAad = aadOf(kind: SpaceBlobKind.canvas);
      final canvas = await seal(
        canvasAad,
        CanvasContent(text: 't', editedAt: 0, editor: author).toJson(),
      );
      expect(
        await openError(canvasAad, canvas, role: 'member'),
        SpaceBlobError.roleNotAllowed,
      );
      expect(
        await openError(
          canvasAad,
          canvas,
          role: 'member',
          canvasEdit: 'members',
        ),
        isNull,
      );
      expect(
        await openError(canvasAad, canvas, role: 'bot', canvasEdit: 'members'),
        SpaceBlobError.roleNotAllowed,
      );
      expect(
        await openError(canvasAad, canvas, role: 'bot', botsEditCanvas: true),
        isNull,
      );
      expect(await openError(canvasAad, canvas, role: 'admin'), isNull);
      expect(
        await openError(canvasAad, canvas, role: 'nobody'),
        SpaceBlobError.roleNotAllowed,
      );

      // AC-F4: `admins` includes the channel manager for the canvas of its
      // channel, never for the space canvas.
      expect(
        await openError(canvasAad, canvas, role: 'manager'),
        SpaceBlobError.roleNotAllowed,
        reason: 'the space canvas has no manager',
      );
      for (final kind in [SpaceKeyKind.open, SpaceKeyKind.private]) {
        final channelCanvasAad = aadOf(
          scope: openId,
          kind: SpaceBlobKind.canvas,
          keyKind: kind,
        );
        final channelCanvas = await seal(
          channelCanvasAad,
          CanvasContent(text: 't', editedAt: 0, editor: author).toJson(),
        );
        expect(
          await openError(channelCanvasAad, channelCanvas, role: 'manager'),
          isNull,
        );
        expect(
          await openError(
            channelCanvasAad,
            channelCanvas,
            role: 'manager',
            canvasEdit: 'members',
          ),
          isNull,
        );
        expect(
          await openError(channelCanvasAad, channelCanvas, role: 'member'),
          SpaceBlobError.roleNotAllowed,
        );
        expect(
          await openError(channelCanvasAad, channelCanvas, role: 'bot'),
          SpaceBlobError.roleNotAllowed,
        );
      }
    });

    test('padding and envelope violations', () async {
      final aad = aadOf();
      final sig = await signContent(signing, aad, spaceState);
      final good = {
        'v': 1,
        'author': author,
        'sig': sig,
        'content': spaceState,
      };
      expect(
        await openError(aad, await rawBlob(key(3), aad, padded(good))),
        isNull,
      );

      // Not a multiple of 1024.
      final short = utf8.encode(jsonEncode({...good, 'pad': ''}));
      expect(
        await openError(aad, await rawBlob(key(3), aad, short)),
        SpaceBlobError.badPadding,
      );
      // Right length, pad not zeros.
      final text = utf8
          .decode(padded(good))
          .replaceFirst('"pad":"0', '"pad":"1');
      expect(
        await openError(aad, await rawBlob(key(3), aad, utf8.encode(text))),
        SpaceBlobError.badPadding,
      );
      // Envelope version, missing author, short signature, not JSON.
      for (final env in [
        {...good, 'v': 2},
        {...good, 'author': null},
        {...good, 'author': author.toUpperCase()},
        {...good, 'sig': base64Encode(List.filled(10, 0))},
        {...good, 'sig': '***'},
        {...good, 'content': 'text'},
      ]) {
        expect(
          await openError(aad, await rawBlob(key(3), aad, padded(env))),
          SpaceBlobError.badEnvelope,
          reason: '$env',
        );
      }
      expect(
        await openError(
          aad,
          await rawBlob(key(3), aad, List.filled(1024, 0x7b)),
        ),
        SpaceBlobError.badEnvelope,
      );
    });

    test('a number JSON cannot re-encode (1e999) is a refusal, not a '
        'throw', () async {
      final aad = aadOf();
      final content = {...spaceState, 'x': 12345};
      final env = {
        'v': 1,
        'author': author,
        'sig': await signContent(signing, aad, content),
        'content': content,
      };
      // Same length, so the padding stays valid.
      final text = utf8
          .decode(padded(env))
          .replaceFirst('"x":12345', '"x":1e999');
      expect(
        await openError(aad, await rawBlob(key(3), aad, utf8.encode(text))),
        SpaceBlobError.invalidContent,
      );
    });

    test(
      'content invalid for the slot is refused after the signature',
      () async {
        final aad = aadOf();
        // A correctly signed CHANNEL state in the SPACE slot: wrong shape is
        // impossible to tell from the AEAD, so the content check catches it.
        final bad = {'v': 1, 'name': ''};
        final blob = await rawBlob(
          key(3),
          aad,
          padded({
            'v': 1,
            'author': author,
            'sig': await signContent(signing, aad, bad),
            'content': bad,
          }),
        );
        expect(await openError(aad, blob), SpaceBlobError.invalidContent);
      },
    );

    test('the sealer refuses content a receiver would refuse', () async {
      expect(
        () => seal(aadOf(), {'v': 1, 'name': ''}),
        throwsA(isA<SpaceCryptoException>()),
      );
      expect(
        () => seal(aadOf(kind: SpaceBlobKind.canvas), {
          'v': 1,
          'text': 'no editor',
        }),
        throwsA(isA<SpaceCryptoException>()),
      );
      // Over 32 KiB of space state.
      // 20 categories of escaped names and 500 ordered channels: over 32 KiB.
      final categories = [
        for (var i = 0; i < 20; i++)
          SpaceCategory(
            id: 'cat${i.toString().padLeft(5, '0')}',
            name: '\u0001' * 40,
          ),
      ];
      final big = SpaceState(
        name: 'x',
        categories: categories,
        order: [
          for (var i = 0; i < maxSpaceOrderEntries; i++)
            SpaceOrderEntry(
              id: '00000000-0000-4000-8000-${i.toString().padLeft(12, '0')}',
              category: categories[i % 20].id,
            ),
        ],
      );
      expect(big.encodedBytes, greaterThan(maxSpaceStateBytes));
      expect(big.validate(), 'too_large');
      expect(
        () => seal(aadOf(), big.toJson()),
        throwsA(isA<SpaceCryptoException>()),
      );
    });

    test('canonical content keeps non-ASCII as UTF-8 and counts escapes', () {
      expect(jsonEncode({'t': 'é🚀'}), '{"t":"é🚀"}');
      expect(canonicalJsonBytes({'t': 'é'}), 10); // {"t":"é"} with é = 2 bytes
      expect(canonicalJsonBytes({'t': '"\\\n\u0001'}), 8 + 2 + 2 + 2 + 6);
    });
  });

  group('canvas size limits (AC-F12)', () {
    test('the largest accepted canvas fits the 256 KiB slot', () async {
      // Fill the content to exactly maxCanvasContentBytes with escaped
      // quotes (2 bytes each) plus ASCII, keeping text within its limit.
      final empty = CanvasContent(
        text: '',
        editedAt: 1765270800000,
        editor: author,
        summary: 'ž' * maxCanvasSummaryLength,
      );
      final room = maxCanvasContentBytes - empty.encodedBytes;
      final quotes = room - maxCanvasTextBytes;
      final text = '"' * quotes + 'a' * (maxCanvasTextBytes - quotes);
      final canvas = CanvasContent(
        text: text,
        editedAt: empty.editedAt,
        editor: author,
        summary: empty.summary,
      );
      expect(utf8.encode(text).length, maxCanvasTextBytes);
      expect(canvas.encodedBytes, maxCanvasContentBytes);
      expect(canvas.validate(), isNull);
      final sealed = await sealSpaceBlob(
        scopeKey: key(3),
        aad: aadOf(kind: SpaceBlobKind.canvas),
        content: canvas.toJson(),
        authorDeviceId: author,
        signingKey: signing,
      );
      expect(sealed.length, lessThanOrEqualTo(spaceBlobLimit('canvas')));

      // One more escaped byte is over the content limit.
      final overQuote = CanvasContent(
        text: '"${text.substring(1).replaceFirst('a', '"')}',
        editedAt: empty.editedAt,
        editor: author,
        summary: empty.summary,
      );
      expect(overQuote.encodedBytes, maxCanvasContentBytes + 1);
      expect(overQuote.validate(), CanvasLimitError.contentTooLong);
      expect(CanvasContent.fromJson(overQuote.toJson()), isNull);
    });

    test('text limit is in UTF-8 bytes, not characters', () {
      final atLimit = CanvasContent(
        text: 'ž' * (maxCanvasTextBytes ~/ 2),
        editedAt: 0,
        editor: author,
      );
      expect(atLimit.validate(), isNull);
      final over = CanvasContent(
        text: '${atLimit.text}a',
        editedAt: 0,
        editor: author,
      );
      expect(over.validate(), CanvasLimitError.textTooLong);
      expect(CanvasContent.fromJson(over.toJson()), isNull);
    });

    test('heavy escaping is tooLong although the text fits', () {
      final escaped = CanvasContent(
        text: '\u0001' * 50000,
        editedAt: 0,
        editor: author,
      );
      expect(utf8.encode(escaped.text).length, lessThan(maxCanvasTextBytes));
      expect(escaped.encodedBytes, greaterThan(maxCanvasContentBytes));
      expect(escaped.validate(), CanvasLimitError.contentTooLong);
    });

    test('summary limits and parse rules', () {
      CanvasContent withSummary(String s) =>
          CanvasContent(text: '', editedAt: 0, editor: author, summary: s);
      expect(withSummary('ぁ' * 120).validate(), isNull);
      expect(
        withSummary('a' * 121).validate(),
        CanvasLimitError.summaryTooLong,
      );
      final json = CanvasContent(
        text: '# T',
        editedAt: 5,
        editor: author,
        summary: 'Added',
      ).toJson();
      expect(json.keys, [
        'v',
        'format',
        'text',
        'editedAt',
        'editor',
        'summary',
      ]);
      expect(CanvasContent.fromJson(json)!.text, '# T');
      expect(
        CanvasContent.fromJson({...json, 'format': 'html'})!.isMarkdown,
        isFalse,
      );
      expect(CanvasContent.fromJson({...json, 'v': 2}), isNull);
      expect(CanvasContent.fromJson({...json, 'editor': 'me'}), isNull);
      expect(CanvasContent.fromJson({...json, 'editedAt': 1.5}), isNull);
      expect(CanvasContent.fromJson({...json, 'editedAt': -1}), isNull);
      expect(CanvasContent.fromJson({...json, 'text': 3}), isNull);
      expect(CanvasContent.fromJson({...json, 'extra': true}), isNotNull);
      expect(CanvasContent.fromJson('x'), isNull);
    });
  });

  group('invite grant', () {
    final secret = List<int>.generate(32, (i) => i);
    late Uint8List wrapped;

    setUpAll(() async {
      wrapped = await wrapInviteGrant(
        secret: secret,
        spaceId: spaceId,
        keyEpoch: 3,
        grant: SpaceInviteGrant(
          spaceKey: Uint8List.fromList(key(7)),
          inviterId: author,
          inviterSigningKey: Uint8List.fromList(signingPub),
        ),
      );
    });

    test('round trip; padded to a fixed size', () async {
      expect(wrapped, hasLength(spaceInviteWrappedLength));
      expect(wrapped.length, lessThanOrEqualTo(320));
      final grant = await unwrapInviteGrant(
        secret: secret,
        spaceId: spaceId,
        keyEpoch: 3,
        wrappedKey: wrapped,
      );
      expect(grant!.spaceKey, key(7));
      expect(grant.inviterId, author);
      expect(grant.inviterSigningKey, signingPub);
    });

    test('wrong secret, space, epoch, tampering or length give null', () async {
      Future<SpaceInviteGrant?> open({
        List<int>? s,
        String space = spaceId,
        int epoch = 3,
        List<int>? w,
      }) => unwrapInviteGrant(
        secret: s ?? secret,
        spaceId: space,
        keyEpoch: epoch,
        wrappedKey: w ?? wrapped,
      );
      expect(await open(s: List.filled(32, 0)), isNull);
      expect(await open(s: List.filled(31, 0)), isNull);
      expect(await open(space: stranger), isNull);
      expect(await open(epoch: 2), isNull);
      expect(await open(w: Uint8List.fromList(wrapped)..[40] ^= 1), isNull);
      expect(await open(w: wrapped.sublist(1)), isNull);
    });

    test('auth token, wrap key and hash are distinct one-way values', () async {
      final auth = await deriveInviteAuthToken(secret);
      final wrap = await deriveInviteWrapKey(secret);
      expect(auth, hasLength(32));
      expect(auth, isNot(wrap));
      final h = inviteAuthTokenHash(auth);
      expect(
        h,
        hash.sha256.convert([
          ...utf8.encode('CallType-SpaceInvite-v1'),
          0,
          ...auth,
        ]).bytes,
      );
      expect(h, isNot(auth));
      expect(
        () => deriveInviteAuthToken(List.filled(16, 0)),
        throwsA(isA<SpaceCryptoException>()),
      );
    });
  });
}

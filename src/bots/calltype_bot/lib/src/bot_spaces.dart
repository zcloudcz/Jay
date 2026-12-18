// ---------------------------------------------------------------------------
// bot_spaces.dart - spaces, space keys and canvases in the bot runtime
// ---------------------------------------------------------------------------
// Contract: arch-spaces-channels.md 5.4 (key messages: bots answer key
// requests), arch-canvas-search-ask.md 1.3 (canvas for bots).
//
// The bot uses the SAME code as the app: SpaceService (keys, refresh, key
// requests) and CanvasReader (fetch, verify, cache) from calltype_core. What
// is bot specific lives here:
// - space keys and decrypted canvases are kept in the bot's ENCRYPTED store
//   (BOT_STORE_KEY), never in the plaintext SQLite next to it, so a copy of
//   the SQLite file (or a model process that can read it) learns neither;
// - every network or ratchet step that SpaceService triggers runs on one
//   serial chain outside the receive queue, because sending a key message
//   needs the crypto queue that the receive path holds;
// - a bot never rotates keys (autoRotate off): it is not an owner or admin,
//   and rotation is a long multi-request flow that a human device runs.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';

import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/space_crypto.dart' show constantTimeEquals;
import 'package:calltype_core/messaging/canvas.dart';
import 'package:calltype_core/messaging/space_key.dart' show spaceKeyType;
import 'package:calltype_core/network/signalr_client.dart'
    show IdentityRelayUnsupported;
import 'package:calltype_core/spaces/canvas_reader.dart';
import 'package:calltype_core/spaces/capabilities.dart';
import 'package:calltype_core/spaces/signer_resolver.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_control_sender.dart';
import 'package:calltype_core/spaces/space_key_store.dart';
import 'package:calltype_core/spaces/space_service.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:calltype_core/storage/secret_store.dart';
import 'package:drift/drift.dart';

import 'bot_context.dart';

/// The capabilities this runtime publishes at every start (A20).
const botRuntimeCapabilities = {
  capabilitySpaces,
  capabilityThreads,
  capabilityCanvas,
  // The runtime shares DeviceDirectory with the app (verified identity
  // transition), so the hub requires every device from it.
  capabilityIdentityMove,
};

/// [SpaceKeyStore] in the bot's encrypted store: one entry per scope,
/// `space-keys:<scopeId>` = JSON list of rows.
class EncryptedSpaceKeyStore implements SpaceKeyStore {
  EncryptedSpaceKeyStore(this._store);

  final SecretStore _store;

  static String _key(String scopeId) => 'space-keys:${scopeId.toLowerCase()}';

  @override
  Future<List<StoredSpaceKey>> keysOf(String scopeId) async {
    final raw = await _store.read(_key(scopeId));
    if (raw == null) return [];
    final rows = <StoredSpaceKey>[];
    try {
      for (final r in jsonDecode(raw) as List) {
        final m = r as Map<String, dynamic>;
        rows.add(
          StoredSpaceKey(
            scopeId: scopeId.toLowerCase(),
            epoch: m['e'] as int,
            key: base64Decode(m['k'] as String),
            commitment: base64Decode(m['c'] as String),
            status: SpaceKeyStatus.values.firstWhere(
              (s) => s.name == m['s'],
              orElse: () => SpaceKeyStatus.staged,
            ),
            receivedAt: DateTime.fromMillisecondsSinceEpoch(
              m['at'] as int,
              isUtc: true,
            ),
          ),
        );
      }
    } catch (_) {
      // A damaged entry counts as no keys: the bot asks for them again.
      return [];
    }
    return rows;
  }

  Future<void> _write(String scopeId, List<StoredSpaceKey> rows) async {
    if (rows.isEmpty) {
      await _store.delete(_key(scopeId));
      return;
    }
    await _store.write(
      _key(scopeId),
      jsonEncode([
        for (final r in rows)
          {
            'e': r.epoch,
            'k': base64Encode(r.key),
            'c': base64Encode(r.commitment),
            's': r.status.name,
            'at': r.receivedAt.millisecondsSinceEpoch,
          },
      ]),
    );
  }

  @override
  Future<void> put(StoredSpaceKey key) async {
    final rows = await keysOf(key.scopeId)
      ..removeWhere(key.sameSlot);
    rows.add(key);
    await _write(key.scopeId, rows);
  }

  @override
  Future<void> remove(String scopeId, int epoch, List<int> commitment) async {
    final rows = await keysOf(scopeId)
      ..removeWhere(
        (r) => r.epoch == epoch && constantTimeEquals(r.commitment, commitment),
      );
    await _write(scopeId, rows);
  }

  @override
  Future<void> removeScope(String scopeId) => _store.delete(_key(scopeId));
}

/// [CanvasCache] in the bot's encrypted store: `canvas:<scopeId>`.
class EncryptedCanvasCache implements CanvasCache {
  EncryptedCanvasCache(this._store);

  final SecretStore _store;

  static String _key(String scopeId) => 'canvas:${scopeId.toLowerCase()}';

  @override
  Future<CanvasSnapshot?> get(String scopeId) async {
    final raw = await _store.read(_key(scopeId));
    if (raw == null) return null;
    try {
      final m = jsonDecode(raw) as Map<String, dynamic>;
      final content = CanvasContent.fromJson(m['content']);
      if (content == null) return null;
      final fetched = m['fetchedAt'] as int?;
      return CanvasSnapshot(
        spaceId: m['spaceId'] as String,
        scopeId: scopeId.toLowerCase(),
        version: m['version'] as int,
        keyEpoch: m['keyEpoch'] as int,
        content: content,
        authorDeviceId: m['author'] as String,
        fetchedAt: fetched == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(fetched, isUtc: true),
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> put(CanvasSnapshot canvas) => _store.write(
    _key(canvas.scopeId),
    jsonEncode({
      'spaceId': canvas.spaceId,
      'version': canvas.version,
      'keyEpoch': canvas.keyEpoch,
      'content': canvas.content.toJson(),
      'author': canvas.authorDeviceId,
      'fetchedAt': canvas.fetchedAt?.millisecondsSinceEpoch,
    }),
  );

  @override
  Future<void> remove(String scopeId) => _store.delete(_key(scopeId));
}

/// [SpaceControlSender] whose encryption goes through the caller's crypto
/// queue ([encrypt]); the hub call is the silent single-device send, and
/// for a `space-key` the identity-bound send ([deliverKey]).
///
/// WHY a key has its own call: a bot answers key requests, and "the
/// requesting device belongs to a member" is decided from the bot's stored
/// attribution, which can be behind (the member revoked that device). The
/// hub's identity-bound relay delivers only while the device is in the
/// member's current list. Same rule as the app's HubSpaceControlSender
/// (spec 2026-12-17-any-device-management, "Keys for other members"): no
/// key for a member's companion ever goes through the plain relay.
class BotSpaceControlSender implements SpaceControlSender {
  BotSpaceControlSender({
    required this.encrypt,
    required this.deliver,
    required this.deliverKey,
  });

  /// `SendReliableIdentityDeviceMessageSilent` of one envelope: to
  /// [deviceId] as a device of [identity]. Throws
  /// [IdentityRelayUnsupported] on an old server.
  final Future<void> Function(
    String identity,
    String deviceId,
    String envelope,
    String id,
  )
  deliverKey;

  /// Envelopes for [deviceId] (inside the bot's crypto queue).
  final Future<Map<String, String>> Function(String deviceId, String payload)
  encrypt;

  /// `SendReliableMessageSilent` of one envelope.
  final Future<void> Function(String deviceId, String envelope, String id)
  deliver;

  @override
  Future<void> send({
    required String deviceId,
    required String toIdentity,
    required String type,
    required String body,
  }) async {
    final id = newSpaceUuid();
    final payload = spaceControlPayload(
      id: id,
      type: type,
      body: body,
      toIdentity: toIdentity,
      createdAt: DateTime.now(),
    );
    final envelopes = await encrypt(deviceId, payload);
    for (final e in envelopes.entries) {
      // A bot is its identity's only device, so every key it sends is for
      // another identity.
      if (type != spaceKeyType) {
        await deliver(e.key, e.value, id);
        continue;
      }
      try {
        await deliverKey(toIdentity, e.key, e.value, id);
      } on IdentityRelayUnsupported {
        // An old server cannot check a companion: only the primary, which
        // IS the identity, may still get the key through the plain relay.
        if (e.key.toLowerCase() != toIdentity.toLowerCase()) rethrow;
        await deliver(e.key, e.value, id);
      }
    }
  }
}

/// Spaces in the bot: key messages, `SpaceChanged`, capability publishing
/// and the canvases a turn gets.
class BotSpaces {
  BotSpaces({
    required SpaceApi api,
    required AppDatabase db,
    required SecretStore store,
    required String selfDeviceId,
    required KeyManager keys,
    required Future<List<String>> Function(String identityId) devicesOf,
    required SpaceControlSender sender,
    required void Function(String line) log,
    this.canvasContextChars = defaultCanvasContextChars,
    this.peerListTtl = const Duration(seconds: 30),
    DateTime Function()? now,
  }) : _api = api,
       _db = db,
       _log = log,
       _now = now ?? DateTime.now,
       capabilities = CapabilityDirectory(api: api) {
    final signers = SignerResolver(
      api: api,
      identities: DriftProtocolStore(db),
      selfDeviceId: selfDeviceId,
      selfSigningKey: () async =>
          (await (await keys.getSigningKeyPair()).extractPublicKey()).bytes,
    );
    service = SpaceService(
      api: api,
      db: db,
      keyStore: EncryptedSpaceKeyStore(store),
      signers: signers,
      capabilities: capabilities,
      sender: sender,
      selfDeviceId: selfDeviceId,
      selfIdentityId: () => selfDeviceId,
      signingKey: keys.getSigningKeyPair,
      devicesOf: devicesOf,
      autoRotate: false,
      now: _now,
    );
    canvases = CanvasReader(
      api: api,
      keys: service.keys,
      signers: signers,
      cache: EncryptedCanvasCache(store),
      onMissingKey: (spaceId) => _run(
        'request keys of $spaceId',
        () => service.requestMissingKeys(spaceId),
      ),
      now: _now,
    );
  }

  final SpaceApi _api;
  final AppDatabase _db;
  final void Function(String) _log;
  final DateTime Function() _now;
  final CapabilityDirectory capabilities;
  late final SpaceService service;
  late final CanvasReader canvases;

  /// `CANVAS_CONTEXT_CHARS`: characters of one canvas a turn gets.
  final int canvasContextChars;

  /// How long a remote "is this identity in one of my spaces" answer holds.
  final Duration peerListTtl;

  /// Scopes whose canvas was read from the server in this process; the next
  /// turn of any other scope reads it first (section 1.3: "at the first
  /// message of a scope"). Cleared by `SpaceChanged`.
  final _fresh = <String>{};

  Future<void> _chain = Future.value();
  var _closed = false;

  ({DateTime at, Set<String> ids})? _remotePeers;

  /// Runs [task] on the serial space chain (never inside the crypto queue).
  /// Errors are logged, never thrown: every step is retried by a later
  /// event, start or key request.
  Future<void> _run(String what, Future<void> Function() task) {
    if (_closed) return Future.value();
    final next = _chain.then((_) async {
      try {
        await task();
      } catch (e) {
        _log('Spaces: $what failed: $e');
      }
    });
    _chain = next;
    return next;
  }

  /// Waits for queued space work (bounded by the caller).
  Future<void> get idle => _chain;

  /// A20 with the complete list; an old server without the endpoint is
  /// ignored (nobody will send space keys to the bot there anyway).
  Future<void> publishCapabilities(String deviceId, Set<String> caps) =>
      _run('publish capabilities', () async {
        try {
          await capabilities.publish(deviceId, caps);
        } on SpaceApiException catch (e) {
          if (e.status != 404) rethrow;
        }
      });

  /// Refreshes every space (connect, start).
  Future<void> refreshAll() => _run('refresh', () async {
    try {
      await service.refreshAll();
    } on SpaceApiException catch (e) {
      if (e.status != 404) rethrow; // 404: a server without spaces
    }
  });

  /// The hub's `SpaceChanged {spaceId, reason, scopeId?}`: a refetch, never
  /// trusted itself. A canvas change only drops the canvas from [_fresh] and
  /// reads it again, so the next turn has the new version without a
  /// restart.
  Future<void> onSpaceChanged(Map<String, dynamic> event) {
    final spaceId = (event['spaceId'] as String?)?.toLowerCase();
    if (spaceId == null) return Future.value();
    final reason = event['reason'];
    final scopeId = (event['scopeId'] as String?)?.toLowerCase();
    _remotePeers = null;
    if (reason == 'canvas' && scopeId != null) {
      _fresh.remove(scopeId);
      return _run('canvas $scopeId', () async {
        await canvases.refresh(spaceId, scopeId);
        _fresh.add(scopeId);
      });
    }
    // Members, keys, channels, rotation: every canvas of the space may be
    // re-sealed or no longer readable, so every scope is read again.
    _fresh.clear();
    return _run('space $spaceId', () => service.handleSpaceChanged(event));
  }

  /// A decrypted `space-key` from [senderIdentityId].
  Future<void> onKeyMessage(String senderIdentityId, String body) => _run(
    'space-key',
    () => service.handleKeyMessage(
      senderIdentityId: senderIdentityId,
      body: body,
    ),
  );

  /// A decrypted `space-key-request` from [senderDeviceId].
  Future<void> onKeyRequest(
    String senderDeviceId,
    String senderIdentityId,
    String body,
  ) => _run(
    'space-key-request',
    () => service.handleKeyRequest(
      senderDeviceId: senderDeviceId,
      senderIdentityId: senderIdentityId,
      body: body,
    ),
  );

  /// Whether [identityId] shares a space with the bot. Used BEFORE
  /// decryption to admit key messages of space members the bridge's own
  /// allowlist does not name (the member who adds the bot sends it the
  /// key). Local roster first; then, at most once per [peerListTtl], the
  /// server's list (read only: nothing is sent from here, it runs inside
  /// the crypto queue). Fail closed.
  Future<bool> isSpacePeer(String identityId) async {
    final id = identityId.toLowerCase();
    final local =
        await (_db.select(_db.spaceMembers).join([
              innerJoin(
                _db.spaces,
                _db.spaces.id.equalsExp(_db.spaceMembers.spaceId),
              ),
            ])..where(
              _db.spaceMembers.deviceId.equals(id) &
                  _db.spaces.deleted.equals(false),
            ))
            .get();
    if (local.isNotEmpty) return true;
    final cached = _remotePeers;
    if (cached != null && _now().difference(cached.at) < peerListTtl) {
      return cached.ids.contains(id);
    }
    try {
      final ids = <String>{};
      for (final s in await _api.listSpaces()) {
        final space = await _api.getSpace(s.spaceId);
        for (final m in space.members) {
          ids.add(m.deviceId);
        }
      }
      _remotePeers = (at: _now(), ids: ids);
      return ids.contains(id);
    } catch (_) {
      return false;
    }
  }

  /// The space of channel [groupId], or null for a standalone group (or a
  /// channel the bot has not learned yet; the next refresh adds it).
  Future<String?> spaceOf(String groupId) async {
    final row = await (_db.select(
      _db.conversations,
    )..where((c) => c.id.equals(groupId.toLowerCase()))).getSingleOrNull();
    return row?.spaceId;
  }

  /// The verified canvas of [scopeId] (cut to [canvasContextChars]), or null
  /// when there is none, it is empty, or it never verified.
  Future<BotCanvas?> canvas(String spaceId, String scopeId) async {
    final scope = scopeId.toLowerCase();
    CanvasSnapshot? snapshot;
    if (_fresh.contains(scope)) {
      snapshot = await canvases.cached(scope);
    } else {
      try {
        final result = await canvases.refresh(spaceId.toLowerCase(), scope);
        snapshot = result.canvas;
        if (result.status != CanvasReadStatus.offline) _fresh.add(scope);
      } catch (e) {
        _log('Spaces: canvas $scope not read: $e');
        snapshot = await canvases.cached(scope);
      }
    }
    if (snapshot == null || snapshot.text.isEmpty) return null;
    final cut = truncateCanvasText(snapshot.text, canvasContextChars);
    return BotCanvas(
      scopeId: scope,
      spaceId: snapshot.spaceId,
      text: cut.text,
      version: snapshot.version,
      editor: snapshot.content.editor,
      truncated: cut.truncated,
    );
  }

  /// Space and channel canvas of the channel [groupId]; both null outside a
  /// space.
  Future<({String? spaceId, BotCanvas? space, BotCanvas? channel})> canvasesFor(
    String groupId,
  ) async {
    final spaceId = await spaceOf(groupId);
    if (spaceId == null) return (spaceId: null, space: null, channel: null);
    return (
      spaceId: spaceId,
      space: await canvas(spaceId, spaceId),
      channel: await canvas(spaceId, groupId),
    );
  }

  Future<void> close() async {
    _closed = true;
    await _chain.timeout(const Duration(seconds: 10), onTimeout: () {});
    service.dispose();
  }
}

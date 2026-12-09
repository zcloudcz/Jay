// ---------------------------------------------------------------------------
// canvas_reader.dart - the SHARED canvas read layer (fetch, verify, cache)
// ---------------------------------------------------------------------------
// Contract: arch-canvas-search-ask.md section 1.1 (read path), section 1.3
// (bots read through this file), arch-spaces-channels.md 5.2 (receiver).
//
// WHY a separate read layer: the bot context (S17/S18) must never depend on
// the editing package (canvas_service.dart, S19). Both the app and the bots
// read through this class, so a canvas that the app refuses (rollback, bad
// signature, a role that may not write it) can never reach a model either.
// ---------------------------------------------------------------------------

import 'package:calltype_protocol/crypto/space_crypto.dart';
import 'package:calltype_protocol/messaging/canvas.dart';
import 'package:drift/drift.dart';

import '../storage/database.dart';
import 'signer_resolver.dart';
import 'space_api.dart';
import 'space_blob_opener.dart';
import 'space_key_store.dart';

/// A verified canvas.
class CanvasSnapshot {
  const CanvasSnapshot({
    required this.spaceId,
    required this.scopeId,
    required this.version,
    required this.keyEpoch,
    required this.content,
    required this.authorDeviceId,
    this.fetchedAt,
  });

  final String spaceId;

  /// Space id or channel group id.
  final String scopeId;
  final int version;
  final int keyEpoch;
  final CanvasContent content;

  /// The authenticated author device of the blob.
  final String authorDeviceId;
  final DateTime? fetchedAt;

  String get text => content.text;
}

/// Where verified canvases are kept between reads.
abstract interface class CanvasCache {
  Future<CanvasSnapshot?> get(String scopeId);
  Future<void> put(CanvasSnapshot canvas);
  Future<void> remove(String scopeId);
}

/// In-memory [CanvasCache] (tests; bots keep theirs in the encrypted store).
class MemoryCanvasCache implements CanvasCache {
  final _rows = <String, CanvasSnapshot>{};

  @override
  Future<CanvasSnapshot?> get(String scopeId) async => _rows[scopeId];

  @override
  Future<void> put(CanvasSnapshot canvas) async =>
      _rows[canvas.scopeId] = canvas;

  @override
  Future<void> remove(String scopeId) async => _rows.remove(scopeId);
}

/// [CanvasCache] over the drift `Canvases` and `CanvasVersions` tables. The
/// draft columns of `Canvases` belong to the editor (S19) and are never
/// touched here; `CanvasVersions` keeps the newest [keepVersions].
class DriftCanvasCache implements CanvasCache {
  DriftCanvasCache(this._db, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  final AppDatabase _db;
  final DateTime Function() _now;

  static const keepVersions = 10;

  @override
  Future<CanvasSnapshot?> get(String scopeId) async {
    final row = await (_db.select(
      _db.canvases,
    )..where((c) => c.scopeId.equals(scopeId))).getSingleOrNull();
    if (row == null || row.version == 0) return null;
    return CanvasSnapshot(
      spaceId: row.spaceId,
      scopeId: row.scopeId,
      version: row.version,
      keyEpoch: row.keyEpoch,
      content: CanvasContent(
        text: row.body,
        editedAt: row.editedAt,
        editor: row.editor,
        summary: row.summary,
      ),
      authorDeviceId: row.authorDeviceId,
      fetchedAt: row.fetchedAt,
    );
  }

  @override
  Future<void> put(CanvasSnapshot canvas) => _db.transaction(() async {
    await _db
        .into(_db.canvases)
        .insertOnConflictUpdate(
          CanvasesCompanion(
            scopeId: Value(canvas.scopeId),
            spaceId: Value(canvas.spaceId),
            version: Value(canvas.version),
            keyEpoch: Value(canvas.keyEpoch),
            body: Value(canvas.content.text),
            editor: Value(canvas.content.editor),
            editedAt: Value(canvas.content.editedAt),
            summary: Value(canvas.content.summary),
            authorDeviceId: Value(canvas.authorDeviceId),
            fetchedAt: Value(canvas.fetchedAt ?? _now().toUtc()),
          ),
        );
    await _db
        .into(_db.canvasVersions)
        .insertOnConflictUpdate(
          CanvasVersionsCompanion.insert(
            scopeId: canvas.scopeId,
            version: canvas.version,
            body: canvas.content.text,
            editor: Value(canvas.content.editor),
            editedAt: Value(canvas.content.editedAt),
            summary: Value(canvas.content.summary),
          ),
        );
    final versions =
        await (_db.select(_db.canvasVersions)
              ..where((v) => v.scopeId.equals(canvas.scopeId))
              ..orderBy([(v) => OrderingTerm.desc(v.version)]))
            .get();
    for (final old in versions.skip(keepVersions)) {
      await (_db.delete(_db.canvasVersions)..where(
            (v) =>
                v.scopeId.equals(old.scopeId) & v.version.equals(old.version),
          ))
          .go();
    }
  });

  /// Access lost (section 6 step 8): the cached text, the draft and the
  /// local versions of the scope go.
  @override
  Future<void> remove(String scopeId) => _db.transaction(() async {
    await (_db.delete(
      _db.canvases,
    )..where((c) => c.scopeId.equals(scopeId))).go();
    await (_db.delete(
      _db.canvasVersions,
    )..where((v) => v.scopeId.equals(scopeId))).go();
  });
}

enum CanvasReadStatus {
  /// A newer canvas was fetched, verified and cached.
  fresh,

  /// The cached canvas is the newest the server lists.
  unchanged,

  /// The scope has no canvas.
  absent,

  /// The key of the blob's epoch is missing; the cached canvas (if any) is
  /// returned.
  missingKey,

  /// The server's blob failed a receiver check ([CanvasReadResult.error]);
  /// the cached canvas (if any) stays.
  refused,

  /// No answer from the server; the cached canvas (if any) is returned.
  offline,
}

class CanvasReadResult {
  const CanvasReadResult(this.status, this.canvas, [this.error]);

  final CanvasReadStatus status;

  /// The newest VERIFIED canvas this device holds (fresh or cached).
  final CanvasSnapshot? canvas;
  final SpaceBlobError? error;
}

class CanvasReader {
  CanvasReader({
    required SpaceApi api,
    required SpaceKeyRing keys,
    required SignerResolver signers,
    required CanvasCache cache,
    this.onMissingKey,
    DateTime Function()? now,
  }) : _api = api,
       _cache = cache,
       _opener = SpaceBlobOpener(keys: keys, signers: signers),
       _now = now ?? DateTime.now;

  final SpaceApi _api;
  final CanvasCache _cache;
  final SpaceBlobOpener _opener;
  final DateTime Function() _now;

  /// Called with the space id when a canvas waits for a key, so the owner of
  /// the reader can run `SpaceService.requestMissingKeys`.
  final void Function(String spaceId)? onMissingKey;

  /// Serializes reads of one scope: two refreshes (event + first message)
  /// must not both fetch and race on the cache.
  final _inFlight = <String, Future<CanvasReadResult>>{};

  Future<CanvasSnapshot?> cached(String scopeId) => _cache.get(scopeId);

  /// Reads the canvas of [scopeId] in [spaceId].
  ///
  /// [listed] is the canvas summary from `GET /spaces/{id}` when the caller
  /// has it: a version not newer than the cached one is answered from the
  /// cache without a request ("cached by version", section 1.3).
  /// [settings] are the space settings the role check uses; [scopeKey] is
  /// the scope's KeyDto (re-seal rule of the S05 open point).
  Future<CanvasReadResult> read({
    required String spaceId,
    required String scopeId,
    required SpaceSettings settings,
    BlobMeta? listed,
    bool listedKnown = false,
    KeyDto? scopeKey,
  }) {
    final running = _inFlight[scopeId];
    if (running != null) return running;
    final run = _read(spaceId, scopeId, settings, listed, listedKnown, scopeKey)
        .whenComplete(() {
          // A block, not an arrow: `remove` returns this very future, and
          // whenComplete would wait for it, i.e. for itself.
          _inFlight.remove(scopeId);
        });
    _inFlight[scopeId] = run;
    return run;
  }

  /// [read] with the settings, listing and key of a fresh `GET /spaces/{id}`.
  Future<CanvasReadResult> refresh(String spaceId, String scopeId) async {
    final SpaceDto space;
    try {
      space = await _api.getSpace(spaceId);
    } on SpaceApiException catch (e) {
      if (e.isOffline) {
        return CanvasReadResult(
          CanvasReadStatus.offline,
          await _cache.get(scopeId),
        );
      }
      rethrow;
    }
    if (scopeId == spaceId) {
      return read(
        spaceId: spaceId,
        scopeId: scopeId,
        settings: space.settings,
        listed: space.canvas,
        listedKnown: true,
        scopeKey: space.key,
      );
    }
    final channel = space.channel(scopeId);
    return read(
      spaceId: spaceId,
      scopeId: scopeId,
      settings: space.settings,
      listed: channel?.canvas,
      listedKnown: channel != null,
      scopeKey: channel?.key,
    );
  }

  Future<CanvasReadResult> _read(
    String spaceId,
    String scopeId,
    SpaceSettings settings,
    BlobMeta? listed,
    bool listedKnown,
    KeyDto? scopeKey,
  ) async {
    final cached = await _cache.get(scopeId);
    if (listedKnown && listed == null) {
      return CanvasReadResult(
        cached == null ? CanvasReadStatus.absent : CanvasReadStatus.unchanged,
        cached,
      );
    }
    if (listed != null && cached != null && listed.version <= cached.version) {
      return CanvasReadResult(CanvasReadStatus.unchanged, cached);
    }
    final BlobDto? blob;
    try {
      blob = await _api.getBlob(spaceId, scopeId, SpaceBlobKind.canvas);
    } on SpaceApiException catch (e) {
      if (e.isOffline) {
        return CanvasReadResult(CanvasReadStatus.offline, cached);
      }
      rethrow;
    }
    if (blob == null) {
      return CanvasReadResult(
        cached == null ? CanvasReadStatus.absent : CanvasReadStatus.unchanged,
        cached,
      );
    }
    final outcome = await _opener.open(
      spaceId: spaceId,
      scopeId: scopeId,
      kind: SpaceBlobKind.canvas,
      blob: blob,
      settings: settings,
      storedVersion: cached?.version ?? 0,
      storedKeyEpoch: cached?.keyEpoch ?? 0,
      scopeKey: scopeKey,
    );
    if (outcome.missingKey) {
      onMissingKey?.call(spaceId);
      return CanvasReadResult(CanvasReadStatus.missingKey, cached);
    }
    if (outcome.error == SpaceBlobError.unchanged) {
      return CanvasReadResult(CanvasReadStatus.unchanged, cached);
    }
    final opened = outcome.blob;
    final content = opened == null
        ? null
        : CanvasContent.fromJson(opened.content);
    if (opened == null || content == null) {
      return CanvasReadResult(
        CanvasReadStatus.refused,
        cached,
        outcome.error ?? SpaceBlobError.invalidContent,
      );
    }
    final snapshot = CanvasSnapshot(
      spaceId: spaceId,
      scopeId: scopeId,
      version: blob.version,
      keyEpoch: blob.keyEpoch,
      content: content,
      authorDeviceId: opened.authorDeviceId,
      fetchedAt: _now().toUtc(),
    );
    await _cache.put(snapshot);
    return CanvasReadResult(CanvasReadStatus.fresh, snapshot);
  }
}

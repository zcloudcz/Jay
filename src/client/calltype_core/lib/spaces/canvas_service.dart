// ---------------------------------------------------------------------------
// canvas_service.dart - the canvas EDITOR (draft, publish, merge)
// ---------------------------------------------------------------------------
// Contract: arch-canvas-search-ask.md sections 1.2 (client) and 1.4 (data
// for the UI). Reading stays in canvas_reader.dart (S08), which the bots
// use too; this file only adds the editing side on top of it.
//
// The rules that matter most, and why:
// - Every limit is checked in BYTES of the sealed content before sealing
//   (CanvasContent.validate): a canvas that would not fit the server slot
//   is `tooLong` on the device, never a 413.
// - Publish sends `baseVersion` = the version the draft was written
//   against. On `version_conflict` the newer canvas is read through the
//   shared reader (so it is verified exactly like any received canvas) and
//   merged line by line with the base from `CanvasVersions`. Only a clean
//   merge is published again; overlapping edits return `conflict` and keep
//   the draft, so nobody's words are overwritten silently (AC-F2, AC-F3).
// - The draft is local and survives every failure (`offline`,
//   `rekeyPending`, `missingKey`, `notAllowed`): only a successful publish
//   or an explicit discard removes it.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';

import 'package:calltype_protocol/crypto/space_crypto.dart';
import 'package:calltype_protocol/messaging/canvas.dart';
import 'package:drift/drift.dart';

import '../storage/database.dart';
import 'canvas_merge.dart';
import 'canvas_reader.dart';
import 'lost_channels.dart';
import 'space_api.dart';
import 'space_service.dart';

/// Characters of one canvas a bot gets as context by default
/// (`CANVAS_CONTEXT_CHARS`, section 1.3); the UI explains the cut with it.
const defaultCanvasContextChars = 8000;

/// Most publish attempts after clean merges (section 1.2: "at most 3
/// rounds").
const _maxPublishRounds = 3;

enum CanvasSaveResult {
  saved,
  mergedAndSaved,
  conflict,
  notAllowed,
  tooLong,
  offline,
  missingKey,
  rekeyPending,
}

/// State of a canvas on this device (section 1.2 state machine).
enum CanvasState {
  /// No canvas and no draft.
  absent,

  /// The newest verified canvas, no draft.
  synced,

  /// A local draft exists.
  editing,

  /// A publish is running.
  publishing,

  /// The last publish met an overlapping edit; see [CanvasView.conflict].
  conflict,

  /// The server lists a newer canvas this device could not accept.
  stale,

  /// The key for the canvas's epoch is missing.
  locked,
}

/// Both sides of an overlapping edit.
class CanvasConflict {
  const CanvasConflict({
    required this.ours,
    required this.theirs,
    required this.theirsVersion,
    this.base,
  });

  /// The text the draft started from; null when it is older than the 10
  /// kept versions.
  final String? base;
  final String ours;
  final String theirs;
  final int theirsVersion;
}

/// Everything the canvas screens show for one scope.
class CanvasView {
  const CanvasView({
    required this.scopeId,
    required this.spaceId,
    required this.state,
    required this.text,
    required this.version,
    required this.editor,
    required this.editedAt,
    required this.canEdit,
    required this.encodedBytes,
    this.summary,
    this.draft,
    this.draftBaseVersion,
    this.conflict,
    this.rekeyPending = false,
    this.contextChars = defaultCanvasContextChars,
  });

  final String scopeId;
  final String? spaceId;
  final CanvasState state;

  /// The newest verified text ('' when absent).
  final String text;
  final int version;

  /// Identity id of the editor ('' when absent).
  final String editor;

  /// Ms since epoch on the editor's clock (0 when absent).
  final int editedAt;
  final String? summary;

  /// This identity may publish here under the settings this device holds.
  final bool canEdit;

  /// The local draft, if any.
  final String? draft;
  final int? draftBaseVersion;

  final CanvasConflict? conflict;

  /// Publishing waits for a key rotation of the scope.
  final bool rekeyPending;

  /// Canonical content bytes of the draft (or of the text without one),
  /// against [maxContentBytes].
  final int encodedBytes;

  /// Characters a bot reads of this canvas.
  final int contextChars;

  static const maxContentBytes = maxCanvasContentBytes;
  static const maxTextBytes = maxCanvasTextBytes;
  static const maxSummaryLength = maxCanvasSummaryLength;
  static const maxSummaryBytes = maxCanvasSummaryBytes;

  bool get hasDraft => draft != null;

  /// The draft does not fit the slot (shown before publishing).
  bool get tooLong =>
      encodedBytes > maxContentBytes ||
      utf8.encode(draft ?? text).length > maxTextBytes;
}

/// One kept local version (undo and "what changed").
class CanvasVersionEntry {
  const CanvasVersionEntry({
    required this.version,
    required this.text,
    required this.editor,
    required this.editedAt,
    this.summary,
  });

  final int version;
  final String text;
  final String editor;
  final int editedAt;
  final String? summary;
}

class CanvasService {
  CanvasService({
    required AppDatabase db,
    required SpaceService spaces,
    required SpaceApi api,
    required CanvasReader reader,
    DateTime Function()? now,
    this.contextChars = defaultCanvasContextChars,
  }) : _db = db,
       _spaces = spaces,
       _api = api,
       _reader = reader,
       _cache = DriftCanvasCache(db, now: now),
       _now = now ?? DateTime.now;

  final AppDatabase _db;
  final SpaceService _spaces;
  final SpaceApi _api;
  final CanvasReader _reader;
  final DriftCanvasCache _cache;
  final DateTime Function() _now;

  /// Characters a bot reads of a canvas (the UI's truncation hint).
  final int contextChars;

  final _publishing = <String>{};
  final _conflicts = <String, CanvasConflict>{};
  final _locked = <String>{};
  final _stale = <String>{};
  final _rekeyPending = <String>{};
  final _pings = StreamController<String>.broadcast();

  void dispose() => _pings.close();

  void _ping(String scopeId) {
    if (!_pings.isClosed) _pings.add(scopeId);
  }

  // -------------------------------------------------------------------------
  // Reading
  // -------------------------------------------------------------------------

  /// The view of [scopeId], updated on every local change.
  Stream<CanvasView> watch(String scopeId) {
    late StreamController<CanvasView> out;
    final subs = <StreamSubscription<Object?>>[];
    var running = false, again = false;
    Future<void> emit() async {
      if (running) {
        again = true;
        return;
      }
      running = true;
      do {
        again = false;
        final v = await view(scopeId);
        if (!out.isClosed) out.add(v);
      } while (again && !out.isClosed);
      running = false;
    }

    out = StreamController<CanvasView>(
      onListen: () {
        subs
          ..add(
            (_db.select(_db.canvases)..where((c) => c.scopeId.equals(scopeId)))
                .watch()
                .listen((_) => unawaited(emit())),
          )
          ..add(
            _pings.stream
                .where((s) => s == scopeId)
                .listen((_) => unawaited(emit())),
          );
      },
      onCancel: () async {
        for (final s in subs) {
          await s.cancel();
        }
      },
    );
    return out.stream;
  }

  /// The current view of [scopeId].
  Future<CanvasView> view(String scopeId) async {
    final row = await _row(scopeId);
    final spaceId = row?.spaceId ?? await _spaceOf(scopeId);
    final version = row?.version ?? 0;
    final text = row?.body ?? '';
    final draft = row?.draftText;
    final conflict = _conflicts[scopeId];
    final CanvasState state;
    if (_publishing.contains(scopeId)) {
      state = CanvasState.publishing;
    } else if (conflict != null) {
      state = CanvasState.conflict;
    } else if (_locked.contains(scopeId)) {
      state = CanvasState.locked;
    } else if (_stale.contains(scopeId)) {
      state = CanvasState.stale;
    } else if (draft != null) {
      state = CanvasState.editing;
    } else if (version == 0) {
      state = CanvasState.absent;
    } else {
      state = CanvasState.synced;
    }
    var pending = _rekeyPending.contains(scopeId);
    if (!pending && spaceId != null && scopeId == spaceId) {
      pending = (await _spaces.localSpace(spaceId))?.rekeyPending ?? false;
    }
    return CanvasView(
      scopeId: scopeId,
      spaceId: spaceId,
      state: state,
      text: text,
      version: version,
      editor: row?.editor ?? '',
      editedAt: row?.editedAt ?? 0,
      summary: row?.summary,
      canEdit: spaceId != null && await canEdit(spaceId, scopeId),
      draft: draft,
      draftBaseVersion: row?.draftBaseVersion,
      conflict: conflict,
      rekeyPending: pending,
      encodedBytes: _content(draft ?? text).encodedBytes,
      contextChars: contextChars,
    );
  }

  /// The newest kept local versions (at most 10), newest first.
  Future<List<CanvasVersionEntry>> versions(String scopeId) async {
    final rows =
        await (_db.select(_db.canvasVersions)
              ..where((v) => v.scopeId.equals(scopeId))
              ..orderBy([(v) => OrderingTerm.desc(v.version)]))
            .get();
    return [
      for (final r in rows)
        CanvasVersionEntry(
          version: r.version,
          text: r.body,
          editor: r.editor,
          editedAt: r.editedAt,
          summary: r.summary,
        ),
    ];
  }

  /// Whether this identity may publish the canvas of [scopeId] under the
  /// settings this device holds (the server checks again, and receivers
  /// check the recorded role). Archived channels are read only.
  Future<bool> canEdit(String spaceId, String scopeId) async {
    final space = await _spaces.localSpace(spaceId);
    if (space == null || space.deleted) return false;
    if (scopeId != spaceId) {
      final conv = await (_db.select(
        _db.conversations,
      )..where((c) => c.id.equals(scopeId))).getSingleOrNull();
      if (conv == null || conv.spaceId != spaceId || conv.channelArchived) {
        return false;
      }
    }
    final self =
        await (_db.select(_db.spaceMembers)..where(
              (m) =>
                  m.spaceId.equals(spaceId) &
                  m.deviceId.equals(_spaces.selfIdentityId),
            ))
            .getSingleOrNull();
    final settings = SpaceSettings.fromJson(
      space.settingsJson == null ? null : jsonDecode(space.settingsJson!),
    );
    // WHY `manager`: `canvasEdit = admins` includes the channel's managers
    // for the canvas of THEIR channel (a manager is the admin of its
    // channel; owner decision 2026-12-11). Space owners and admins keep
    // their own role, a bot is always judged as a bot (botsEditCanvas),
    // like the server does.
    var role = self?.isBot == true ? 'bot' : space.role;
    if (role == 'member' && scopeId != spaceId) {
      final manages =
          await (_db.select(
                _db.backupState,
              )..where((r) => r.key.equals('$channelManagerKeyPrefix$scopeId')))
              .getSingleOrNull();
      if (manages != null) role = 'manager';
    }
    return spaceBlobWriteAllowed(
      kind: SpaceBlobKind.canvas,
      spaceScope: scopeId == spaceId,
      authorRole: role,
      canvasEdit: settings.canvasEdit,
      botsEditCanvas: settings.botsEditCanvas,
    );
  }

  /// Fetches, verifies and stores the newest canvas (on open and on
  /// `SpaceChanged` reason `canvas`). Access lost (403/404) clears the
  /// cached text, the draft and the local versions of the scope.
  Future<CanvasReadStatus> refresh(String spaceId, String scopeId) async {
    final CanvasReadResult result;
    try {
      result = await _reader.refresh(spaceId, scopeId);
    } on SpaceApiException catch (e) {
      if (e.status == 403 || e.status == 404) {
        await _cache.remove(scopeId);
        _conflicts.remove(scopeId);
        // Let the space service record the lost membership too, so
        // [canEdit] and the space list agree with what was just cleared.
        try {
          await _spaces.refresh(spaceId);
        } on Object {
          // The next sync records it.
        }
        _ping(scopeId);
        return CanvasReadStatus.refused;
      }
      rethrow;
    }
    switch (result.status) {
      case CanvasReadStatus.missingKey:
        _locked.add(scopeId);
      case CanvasReadStatus.refused:
        _stale.add(scopeId);
      case CanvasReadStatus.fresh:
      case CanvasReadStatus.unchanged:
      case CanvasReadStatus.absent:
        _locked.remove(scopeId);
        _stale.remove(scopeId);
      case CanvasReadStatus.offline:
        break;
    }
    _ping(scopeId);
    return result.status;
  }

  // -------------------------------------------------------------------------
  // Editing
  // -------------------------------------------------------------------------

  /// Stores [text] as the local draft (no network). The first draft is
  /// based on the version this device holds now.
  Future<void> saveDraft(String scopeId, String text) async {
    final spaceId = await _spaceOf(scopeId);
    if (spaceId == null) throw StateError('not a space scope: $scopeId');
    await _db.transaction(() async {
      final row = await _row(scopeId);
      if (row == null) {
        await _db
            .into(_db.canvases)
            .insert(
              CanvasesCompanion.insert(
                scopeId: scopeId,
                spaceId: spaceId,
                draftText: Value(text),
                draftBaseVersion: const Value(0),
              ),
            );
        return;
      }
      await _writeDraft(scopeId, text, row.draftBaseVersion ?? row.version);
    });
  }

  /// Drops the local draft and a pending conflict.
  Future<void> discardDraft(String scopeId) async {
    _conflicts.remove(scopeId);
    await (_db.update(
      _db.canvases,
    )..where((c) => c.scopeId.equals(scopeId))).write(
      const CanvasesCompanion(
        draftText: Value(null),
        draftBaseVersion: Value(null),
      ),
    );
    _ping(scopeId);
  }

  /// Resolves a conflict with [text] (the user's reconciliation): the draft
  /// becomes [text] based on the version that won. Then [publish].
  Future<void> resolveConflict(String scopeId, String text) async {
    final c = _conflicts.remove(scopeId);
    final row = await _row(scopeId);
    await _writeDraft(scopeId, text, c?.theirsVersion ?? row?.version ?? 0);
    _ping(scopeId);
  }

  /// Publishes a kept local version as a NEW version.
  Future<CanvasSaveResult> restoreVersion(
    String scopeId,
    int version, {
    String? summary,
  }) async {
    final old =
        await (_db.select(_db.canvasVersions)..where(
              (v) => v.scopeId.equals(scopeId) & v.version.equals(version),
            ))
            .getSingleOrNull();
    if (old == null) throw StateError('no local version $version');
    final row = await _row(scopeId);
    await _writeDraft(scopeId, old.body, row?.version ?? 0);
    return publish(scopeId, summary: summary);
  }

  /// Clears the canvas (publishes an empty text).
  Future<CanvasSaveResult> clear(String scopeId, {String? summary}) async {
    await saveDraft(scopeId, '');
    final row = await _row(scopeId);
    await _writeDraft(scopeId, '', row?.version ?? 0);
    return publish(scopeId, summary: summary);
  }

  /// Publishes the draft (section 1.2). Without a draft there is nothing to
  /// publish and the result is `saved`.
  Future<CanvasSaveResult> publish(String scopeId, {String? summary}) async {
    final first = await _row(scopeId);
    final spaceId = first?.spaceId ?? await _spaceOf(scopeId);
    if (first == null || first.draftText == null || spaceId == null) {
      return CanvasSaveResult.saved;
    }
    if (!await canEdit(spaceId, scopeId)) return CanvasSaveResult.notAllowed;
    final note = summary?.trim().isEmpty ?? true ? null : summary!.trim();
    if (_content(first.draftText!, note).validate() != null) {
      return CanvasSaveResult.tooLong;
    }
    _publishing.add(scopeId);
    _ping(scopeId);
    try {
      return await _publish(spaceId, scopeId, note);
    } finally {
      _publishing.remove(scopeId);
      _ping(scopeId);
    }
  }

  Future<CanvasSaveResult> _publish(
    String spaceId,
    String scopeId,
    String? note,
  ) async {
    var merged = false;
    for (var round = 0; round < _maxPublishRounds; round++) {
      final row = (await _row(scopeId))!;
      final draft = row.draftText!;
      final base = row.draftBaseVersion ?? row.version;
      final content = _content(draft, note);
      // A merge can grow the text past the limits.
      if (content.validate() != null) return CanvasSaveResult.tooLong;
      final ({List<int> ciphertext, int keyEpoch, String keyKind}) sealed;
      try {
        sealed = await _spaces.sealScopeBlob(
          spaceId: spaceId,
          scopeId: scopeId,
          kind: SpaceBlobKind.canvas,
          version: base + 1,
          content: content.toJson(),
        );
      } on SpaceServiceException catch (e) {
        return e.code == 'missing_key'
            ? CanvasSaveResult.missingKey
            : CanvasSaveResult.notAllowed;
      }
      try {
        final written = await _api.putBlob(
          spaceId,
          scopeId,
          SpaceBlobKind.canvas,
          baseVersion: base,
          keyEpoch: sealed.keyEpoch,
          keyKind: sealed.keyKind,
          ciphertext: sealed.ciphertext,
        );
        await _cache.put(
          CanvasSnapshot(
            spaceId: spaceId,
            scopeId: scopeId,
            version: written.version,
            keyEpoch: written.keyEpoch,
            content: content,
            authorDeviceId: _spaces.selfDeviceId,
            fetchedAt: _now().toUtc(),
          ),
        );
        await _writeDraft(scopeId, null, null);
        _conflicts.remove(scopeId);
        _rekeyPending.remove(scopeId);
        _stale.remove(scopeId);
        _locked.remove(scopeId);
        return merged
            ? CanvasSaveResult.mergedAndSaved
            : CanvasSaveResult.saved;
      } on SpaceApiException catch (e) {
        if (e.isOffline) return CanvasSaveResult.offline;
        if (e.status == 403) return CanvasSaveResult.notAllowed;
        if (e.status == 413) return CanvasSaveResult.tooLong;
        if (e.code == 'rekey_pending') {
          _rekeyPending.add(scopeId);
          return CanvasSaveResult.rekeyPending;
        }
        if (e.code == 'stale_key_epoch') {
          // A rotation committed since this device sealed: learn the new
          // epoch and seal again (the key may still be on its way).
          await _spaces.refresh(spaceId);
          continue;
        }
        if (e.code != 'version_conflict') rethrow;
      }
      final outcome = await _mergeAfterConflict(spaceId, scopeId, base, draft);
      if (outcome != null) return outcome;
      merged = true;
    }
    return CanvasSaveResult.conflict;
  }

  /// Reads the canvas that won through the shared reader and merges the
  /// draft into it. Null = merged cleanly, the draft is rebased: publish
  /// again. Otherwise the final result.
  Future<CanvasSaveResult?> _mergeAfterConflict(
    String spaceId,
    String scopeId,
    int base,
    String draft,
  ) async {
    final CanvasReadResult read;
    try {
      read = await _reader.refresh(spaceId, scopeId);
    } on SpaceApiException catch (e) {
      if (e.isOffline) return CanvasSaveResult.offline;
      if (e.status == 403 || e.status == 404) {
        return CanvasSaveResult.notAllowed;
      }
      rethrow;
    }
    if (read.status == CanvasReadStatus.offline) {
      return CanvasSaveResult.offline;
    }
    if (read.status == CanvasReadStatus.missingKey) {
      _locked.add(scopeId);
      return CanvasSaveResult.missingKey;
    }
    final theirs = read.canvas;
    if (theirs == null || theirs.version <= base) {
      // The newer canvas did not verify: never publish over it blindly.
      _stale.add(scopeId);
      return CanvasSaveResult.conflict;
    }
    final baseText = base == 0 ? '' : await _versionText(scopeId, base);
    final result = baseText == null
        ? const CanvasMergeResult.conflict()
        : mergeCanvasText(baseText, draft, theirs.text);
    if (result.conflict) {
      _conflicts[scopeId] = CanvasConflict(
        base: baseText,
        ours: draft,
        theirs: theirs.text,
        theirsVersion: theirs.version,
      );
      return CanvasSaveResult.conflict;
    }
    await _writeDraft(scopeId, result.text, theirs.version);
    return null;
  }

  // -------------------------------------------------------------------------
  // Helpers
  // -------------------------------------------------------------------------

  CanvasContent _content(String text, [String? summary]) => CanvasContent(
    text: text,
    editedAt: _now().millisecondsSinceEpoch,
    editor: _spaces.selfIdentityId,
    summary: summary,
  );

  Future<CanvasRow?> _row(String scopeId) => (_db.select(
    _db.canvases,
  )..where((c) => c.scopeId.equals(scopeId))).getSingleOrNull();

  Future<String?> _versionText(String scopeId, int version) async =>
      (await (_db.select(_db.canvasVersions)..where(
                (v) => v.scopeId.equals(scopeId) & v.version.equals(version),
              ))
              .getSingleOrNull())
          ?.body;

  Future<void> _writeDraft(String scopeId, String? text, int? base) =>
      (_db.update(_db.canvases)..where((c) => c.scopeId.equals(scopeId))).write(
        CanvasesCompanion(
          draftText: Value(text),
          draftBaseVersion: Value(base),
        ),
      );

  /// The space of a scope: the scope itself for a space canvas, the
  /// conversation's space for a channel canvas.
  Future<String?> _spaceOf(String scopeId) async {
    if (await _spaces.localSpace(scopeId) != null) return scopeId;
    final conv = await (_db.select(
      _db.conversations,
    )..where((c) => c.id.equals(scopeId))).getSingleOrNull();
    return conv?.spaceId;
  }
}

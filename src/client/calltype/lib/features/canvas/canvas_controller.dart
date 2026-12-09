// ---------------------------------------------------------------------------
// canvas_controller.dart - app state of one canvas (S19)
// ---------------------------------------------------------------------------
// Contract: arch-canvas-search-ask.md sections 1.2 and 1.4; ui.md section 6.
// Every action goes through CanvasService (calltype_core); this class keeps
// the latest CanvasView of ONE scope, the local versions and the result of
// the last publish for the canvas panel. No widget and no text lives here
// (the screens are S20).
// ---------------------------------------------------------------------------

import 'dart:async';

import 'package:calltype_core/spaces/canvas_reader.dart';
import 'package:calltype_core/spaces/canvas_service.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:flutter/foundation.dart';

class CanvasController extends ChangeNotifier {
  CanvasController({
    required CanvasService service,
    required this.spaceId,
    required this.scopeId,
  }) : _service = service;

  final CanvasService _service;
  final String spaceId;

  /// The space id (space canvas) or the channel's group id.
  final String scopeId;

  StreamSubscription<CanvasView>? _sub;
  CanvasView? _view;
  List<CanvasVersionEntry> _versions = const [];
  CanvasSaveResult? _lastResult;
  CanvasReadStatus? _lastRead;
  bool _disposed = false;

  CanvasView? get view => _view;
  List<CanvasVersionEntry> get versions => _versions;

  /// Result of the last publish, restore or clear (for the status line).
  CanvasSaveResult? get lastResult => _lastResult;

  /// Result of the last refresh (`offline`, `missingKey` hints).
  CanvasReadStatus? get lastRead => _lastRead;

  /// Starts watching the scope and refreshes it from the server once.
  Future<void> open() async {
    _sub ??= _service.watch(scopeId).listen((v) {
      _view = v;
      // A revoked scope is also purged from the on-screen history.
      if (v.version == 0) _versions = const [];
      _notify();
    });
    _view = await _service.view(scopeId);
    _notify();
    await refresh();
  }

  /// Fetches the newest canvas (also the Retry of a missing key).
  Future<void> refresh() async {
    try {
      _lastRead = await _service.refresh(spaceId, scopeId);
    } on SpaceApiException catch (e) {
      if (!e.isOffline) rethrow;
      _lastRead = CanvasReadStatus.offline;
    }
    await _reload();
  }

  Future<void> saveDraft(String text) async {
    await _service.saveDraft(scopeId, text);
    await _reload();
  }

  Future<void> discardDraft() async {
    await _service.discardDraft(scopeId);
    await _reload();
  }

  Future<CanvasSaveResult> publish({String? summary}) =>
      _result(_service.publish(scopeId, summary: summary));

  Future<CanvasSaveResult> resolveConflict(String text, {String? summary}) =>
      _result(() async {
        await _service.resolveConflict(scopeId, text);
        return _service.publish(scopeId, summary: summary);
      }());

  Future<CanvasSaveResult> restore(int version, {String? summary}) =>
      _result(_service.restoreVersion(scopeId, version, summary: summary));

  Future<CanvasSaveResult> clear({String? summary}) =>
      _result(_service.clear(scopeId, summary: summary));

  Future<CanvasSaveResult> _result(Future<CanvasSaveResult> run) async {
    final result = await run;
    _lastResult = result;
    await _reload();
    return result;
  }

  Future<void> _reload() async {
    _view = await _service.view(scopeId);
    _versions = await _service.versions(scopeId);
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_sub?.cancel());
    super.dispose();
  }
}

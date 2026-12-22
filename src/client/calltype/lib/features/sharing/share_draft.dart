import 'dart:convert';
import 'package:calltype_core/storage/secret_store.dart';
import 'share_intake.dart';
import 'share_send_service.dart';

/// The FIFO coordinator presents only the head batch. Its editable snapshot
/// has no send authority and never occupies a committed review or receipt.
class ShareDraft {
  ShareDraft(this.storage, this.identity);
  final SecretStore storage;
  final String identity;
  String get _key => 'ct_share_edit:$identity';
  String? _pending;
  Future<void> _tail = Future.value();
  Future<void> get idle => _tail;

  void _check(ShareSession session) {
    session.check();
    if (session.identity != identity || session.drop) {
      throw StateError('Wrong session');
    }
  }

  Future<void> save(
    ShareSession session,
    SharedPayload payload,
    ShareReview review,
  ) {
    _check(session);
    // Let accepted edits finish after focus loss. Reads and reset must wait
    // for the last write, even if a platform write fails.
    final snapshot = _pending = jsonEncode({
      'id': payload.id,
      'created': payload.createdAt.millisecondsSinceEpoch,
      'review': review.toJson(),
    });
    final write = _tail.then((_) async {
      // Skip superseded writes if typing outruns the secure store. Keep the
      // newest edit in this session if the platform rejects a write.
      if (_pending != snapshot) return;
      await storage.write(_key, snapshot);
      if (_pending == snapshot) _pending = null;
    });
    _tail = write.catchError((Object _) {});
    return write;
  }

  Future<ShareReview?> load(ShareSession session, String id) async {
    _check(session);
    await idle;
    _check(session);
    final raw = _pending ?? await storage.read(_key);
    _check(session);
    if (raw == null) return null;
    final data = jsonDecode(raw) as Map<String, dynamic>;
    if (data['id'] != id) return null;
    return ShareReview.fromJson(data['review'] as Map<String, dynamic>);
  }

  Future<void> clear([String? id]) async {
    await idle;
    if (id != null) {
      final raw = _pending ?? await storage.read(_key);
      if (raw == null || jsonDecode(raw)['id'] != id) return;
    }
    await storage.delete(_key);
    _pending = null;
  }

  Future<void> prune(ShareSession session, DateTime now) async {
    _check(session);
    await idle;
    _check(session);
    final raw = _pending ?? await storage.read(_key);
    _check(session);
    if (raw == null) return;
    final created = DateTime.fromMillisecondsSinceEpoch(
      jsonDecode(raw)['created'] as int,
    );
    if (now.difference(created) >= const Duration(hours: 24)) {
      await clear();
    }
  }
}

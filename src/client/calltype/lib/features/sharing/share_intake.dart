import 'dart:convert';
import 'package:calltype_core/media/media_info.dart';

/// The native adapters stage files; they never know contacts or send them.
/// Flutter consumes this draft only after the foreground unlock gate opens.
const maxShareItems = 20;
const maxShareTextBytes = 64 * 1024;
const maxShareBatchBytes = 512 * 1024 * 1024;

class SharedItem {
  const SharedItem({
    required this.path,
    required this.name,
    required this.size,
    required this.mime,
  });
  final String path;
  final String name;
  final String mime;
  final int size;

  static SharedItem parse(Object? raw) {
    if (raw is! Map) throw const FormatException('Invalid shared item');
    final path = raw['path'];
    final name = raw['name'];
    final size = raw['size'];
    final mime = raw['mime'];
    if (path is! String ||
        path.isEmpty ||
        path.contains('\x00') ||
        name is! String ||
        name.isEmpty ||
        name.length > 255 ||
        name == '.' ||
        name == '..' ||
        RegExp(r'[/\\\x00-\x1f\x7f]').hasMatch(name) ||
        size is! int ||
        size < 0 ||
        size > maxShareBatchBytes ||
        mime is! String ||
        mime.length > 128 ||
        !RegExp(r'^[a-zA-Z0-9.+-]+/[a-zA-Z0-9.+-]+$').hasMatch(mime)) {
      throw const FormatException('Invalid shared item');
    }
    return SharedItem(
      path: path,
      name: normalizeMediaName(name),
      size: size,
      mime: mime,
    );
  }
}

class SharedPayload {
  const SharedPayload({
    required this.id,
    required this.createdAt,
    required this.text,
    required this.items,
    this.error,
  });
  final String id;
  final DateTime createdAt;
  final String text;
  final List<SharedItem> items;

  /// A staging failure is visible, never a silently partial batch.
  final String? error;

  static SharedPayload parse(Object? raw) {
    if (raw is! Map ||
        raw['v'] != 1 ||
        raw['id'] is! String ||
        !RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
        ).hasMatch(raw['id'] as String) ||
        raw['createdAt'] is! int ||
        raw['text'] is! String ||
        raw['items'] is! List ||
        (raw['items'] as List).length > maxShareItems ||
        utf8.encode(raw['text'] as String).length > maxShareTextBytes ||
        (raw['error'] != null && raw['error'] is! String)) {
      throw const FormatException('Invalid shared payload');
    }
    final items = (raw['items'] as List).map(SharedItem.parse).toList();
    if (items.fold<int>(0, (n, item) => n + item.size) > maxShareBatchBytes ||
        (items.isEmpty &&
            (raw['text'] as String).trim().isEmpty &&
            raw['error'] == null)) {
      throw const FormatException('Empty or oversized shared payload');
    }
    return SharedPayload(
      id: raw['id'] as String,
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        raw['createdAt'] as int,
        isUtc: true,
      ),
      text: raw['text'] as String,
      items: List.unmodifiable(items),
      error: raw['error'] as String?,
    );
  }
}

abstract interface class ShareIntake {
  /// Ready manifests in FIFO order. Listing does not claim or delete a draft.
  Future<List<SharedPayload>> pending();
  Stream<void> get changes;
  Future<void> clear(String id);
}

/// A synchronous foreground gate is closed BEFORE any asynchronous app-lock
/// check on resume. The navigator staying mounted is not proof of unlock.
class ShareGate {
  bool resumed = false;
  bool onboarded = false;
  bool unlocked = false;
  bool callActive = false;
  String? identity;
  int _epoch = 0;
  int _dropEpoch = 0;
  bool _desktopInactive = false;

  /// Only an already verified window may keep staging user drops. Revoke
  /// review and send leases even if focus immediately returns.
  void loseDesktopFocus() {
    _desktopInactive = canStageDrop;
    resumed = false;
    _epoch++;
  }

  void close() {
    _desktopInactive = false;
    _dropEpoch++;
    unlocked = false;
    _epoch++;
  }

  /// A lease also detects lock then unlock during an awaited file import.
  /// Merely checking canPresent afterwards would accept that stale action.
  ShareSession capture() {
    if (!canPresent) throw StateError('Share session unavailable');
    return ShareSession._(this, _epoch, identity!);
  }

  bool get _verified =>
      onboarded && unlocked && !callActive && identity != null;
  bool get canPresent => resumed && _verified;
  bool get canStageDrop => (resumed || _desktopInactive) && _verified;

  ShareSession captureDrop() {
    if (!canStageDrop) throw StateError('Drop unavailable');
    return ShareSession._(this, _dropEpoch, identity!, drop: true);
  }
}

class ShareSession {
  ShareSession._(this._gate, this._epoch, this.identity, {this.drop = false});
  final bool drop;
  final ShareGate _gate;
  final int _epoch;
  final String identity;

  void check() {
    final valid = drop
        ? _gate.canStageDrop && _gate._dropEpoch == _epoch
        : _gate.canPresent && _gate._epoch == _epoch;
    if (!valid || _gate.identity != identity) {
      throw StateError('Share session changed');
    }
  }
}

/// Serializes chooser presentations and rechecks the session after every await.
/// The UI's review/send action must recheck [ShareGate.canPresent] too.
class ShareCoordinator {
  ShareCoordinator({
    required this.intake,
    required this.gate,
    required this.present,
  });
  final ShareIntake intake;
  final ShareGate gate;

  /// Returns true only after successful local import or explicit cancellation.
  /// False keeps the draft pending (e.g. cancelled unlock or navigation).
  final Future<bool> Function(SharedPayload payload) present;
  bool _running = false;
  bool _disposed = false;
  final Set<String> _presented = {};
  final Set<String> _consumed = {};

  Future<void> drain() async {
    if (_running || _disposed || !gate.canPresent) return;
    _running = true;
    final epoch = gate._epoch;
    final identity = gate.identity;
    try {
      final queue = List<SharedPayload>.of(await intake.pending());
      for (final payload in queue) {
        if (_disposed ||
            !gate.canPresent ||
            gate._epoch != epoch ||
            gate.identity != identity) {
          return;
        }
        if (_presented.contains(payload.id)) continue;
        _presented.add(payload.id);
        try {
          // A successful local handoff is already durable. A lock appearing
          // afterwards must not make the user send the batch a second time.
          final consumed =
              _consumed.contains(payload.id) || await present(payload);
          if (!consumed) return;
          _consumed.add(payload.id);
          await intake.clear(payload.id);
          _consumed.remove(payload.id);
        } finally {
          _presented.remove(payload.id);
        }
      }
    } finally {
      _running = false;
    }
  }

  /// On identity switch pending drafts must be explicitly discarded by the
  /// native adapter, not assigned to a different signed-in identity.
  void dispose() {
    _disposed = true;
    gate.close();
    _presented.clear();
  }
}

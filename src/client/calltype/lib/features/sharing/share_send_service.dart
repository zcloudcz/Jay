import 'dart:async';
import 'dart:convert';

import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/secret_store.dart';
import 'package:drift/drift.dart';
import 'package:dio/dio.dart';
import 'package:image_picker/image_picker.dart' show XFile;
import 'package:uuid/uuid.dart';

import '../chat/attachment_media.dart';
import '../chat/chat_controller.dart';
import '../chat/image_compression.dart';
import '../media/media_service.dart';
import 'share_intake.dart';
import 'share_draft.dart';

/// The explicit review snapshot. Original item indexes preserve removals/order.
/// Text is a separate message; caption belongs to the first retained file only.
class ShareReview {
  ShareReview({
    required this.conversationId,
    required this.text,
    required List<int> items,
    this.caption = '',
    List<int> resized = const [],
  }) : items = List.unmodifiable(items),
       resized = List.unmodifiable(resized);
  final String conversationId;
  final String text;
  final String caption;
  final List<int> items;
  final List<int> resized;

  Map<String, Object> toJson() => {
    'conversation': conversationId,
    'text': text,
    'caption': caption,
    'items': items,
    if (resized.isNotEmpty) 'resized': resized,
  };

  static ShareReview fromJson(Map<String, dynamic> json) => ShareReview(
    conversationId: json['conversation'] as String,
    text: json['text'] as String,
    caption: json['caption'] as String,
    items: (json['items'] as List).cast<int>(),
    resized: (json['resized'] as List?)?.cast<int>() ?? const [],
  );
}

/// Local import success, NOT network delivery success. The normal outbox owns
/// retry after each atomic receipt/message commit, including after app restart.
class ShareSendService {
  ShareSendService({
    required this.database,
    required this.secrets,
    required this.intake,
    required this.gate,
    required this.identity,
    required this.canSend,
    required this.media,
    Future<PickedMedia> Function(SharedItem)? openFile,
    Future<void> Function(Duration)? waitForRateLimit,
  }) : _openFile = openFile ?? openNativeFile,
       _waitForRateLimit = waitForRateLimit ?? Future<void>.delayed;

  late final draft = ShareDraft(secrets, identity);
  final AppDatabase database;
  final SecretStore secrets;
  final ShareIntake intake;
  final ShareGate gate;
  final String identity;
  final MediaService media;

  /// Revalidate current membership, block state and write permission. Required,
  /// because a chooser result is not proof of permission at send time.
  final Future<bool> Function(ChatController) canSend;
  final Future<PickedMedia> Function(SharedItem) _openFile;
  final Future<void> Function(Duration) _waitForRateLimit;

  Future<T> _rateLimited<T>(
    Future<T> Function() action,
    void Function() check,
  ) => withShareRateLimit(action, check, wait: _waitForRateLimit);

  static final _busy = Expando<bool>();
  Completer<void>? _importing;
  static const _uuid = Uuid();
  String _receiptKey(String id) => 'share:receipt:$identity:$id';
  String _reviewKey(String id) => 'ct_share_review:$identity:$id';

  Future<Map<String, dynamic>?> _receipt(String id) async {
    final row = await (database.select(
      database.backupState,
    )..where((s) => s.key.equals(_receiptKey(id)))).getSingleOrNull();
    return row == null ? null : jsonDecode(row.value) as Map<String, dynamic>;
  }

  Future<void> _writeReceipt(String id, Map<String, dynamic> row) => database
      .into(database.backupState)
      .insertOnConflictUpdate(
        BackupStateCompanion.insert(
          key: _receiptKey(id),
          value: jsonEncode(row),
        ),
      );

  ShareSession _session() {
    final session = gate.capture();
    if (session.identity != identity) {
      throw StateError('Share identity changed');
    }
    return session;
  }

  /// Restores an interrupted review without putting text/captions/paths in the
  /// plaintext database or backup. Pass the session's real SecureStorage here.
  Future<ShareReview?> loadReview(String id) async {
    final session = _session();
    final value = await secrets.read(_reviewKey(id));
    session.check();
    return value == null
        ? null
        : ShareReview.fromJson(jsonDecode(value) as Map<String, dynamic>);
  }

  void _validate(SharedPayload payload, ShareReview review) {
    if (DateTime.now().difference(payload.createdAt) >=
            const Duration(hours: 24) ||
        payload.error != null ||
        review.conversationId.isEmpty ||
        utf8.encode(review.text).length > maxShareTextBytes ||
        review.caption.length > 4096 ||
        (review.items.isEmpty && review.caption.isNotEmpty) ||
        review.resized.any((i) => !review.items.contains(i)) ||
        review.items.toSet().length != review.items.length ||
        review.items.any((i) => i < 0 || i >= payload.items.length) ||
        (review.items.isEmpty && review.text.trim().isEmpty)) {
      throw ArgumentError('Invalid share review');
    }
  }

  /// Called only by explicit Send. Never use on target selection/route entry.
  /// Once started, the target/review cannot change: retry the remaining items,
  /// or cancel them. Completed items are never reinserted, even if deleted.
  Future<List<String>> send({
    required SharedPayload payload,
    required ShareReview review,
    required ChatController chat,
  }) async {
    if (_busy[database] == true) {
      throw StateError('Share import already running');
    }
    _busy[database] = true;
    _importing = Completer<void>();
    try {
      final session = _session();
      _validate(payload, review);
      void check() {
        session.check();
        if (DateTime.now().difference(payload.createdAt) >=
            const Duration(hours: 24)) {
          throw StateError('Share expired');
        }
        if (chat.myIdentityId != identity ||
            chat.conversationId != review.conversationId ||
            !identical(chat.media, media) ||
            chat.threadRootId != null) {
          throw StateError('Share target changed');
        }
      }

      check();
      if (!await _rateLimited(() => canSend(chat), check)) {
        throw StateError('Share target not writable');
      }
      check();
      final snapshot = jsonEncode(review.toJson());
      final saved = await secrets.read(_reviewKey(payload.id));
      check();
      var receipt = await _receipt(payload.id);
      check();
      if (receipt?['cancelled'] == true) throw StateError('Share cancelled');
      if (receipt != null && receipt['complete'] == true) {
        await _cleanup(payload.id);
        return (receipt['ids'] as List).cast<String>();
      }
      if (saved != null && saved != snapshot) {
        throw StateError('Share review already committed');
      }
      if (saved == null) {
        if (receipt != null) throw StateError('Share review unavailable');
        await secrets.write(_reviewKey(payload.id), snapshot);
        check();
      }
      final hasText = review.text.trim().isNotEmpty;
      final count = review.items.length + (hasText ? 1 : 0);
      receipt ??= {
        'v': 1,
        'createdAt': payload.createdAt.millisecondsSinceEpoch,
        'ids': List.generate(count, (_) => _uuid.v4()),
        'done': List.filled(count, false),
        'complete': false,
      };
      await _writeReceipt(payload.id, receipt);
      check();
      final ids = (receipt['ids'] as List).cast<String>();
      final done = (receipt['done'] as List).cast<bool>();
      for (var n = 0; n < ids.length; n++) {
        check();
        if (done[n]) continue;
        // The batch entrance and beforeCommit check bracket file streaming.
        // A second identical pre-stream roster fetch per item adds no safety.
        final isText = hasText && n == 0;
        final fileIndex = n - (hasText ? 1 : 0);
        var file = isText
            ? null
            : await _openFile(payload.items[review.items[fileIndex]]);
        check();
        if (file != null && review.resized.contains(review.items[fileIndex])) {
          file = await resizedPhoto(file);
          check();
        }
        await _rateLimited(
          () => chat.importSharedMessage(
            handoff: ChatLocalHandoff(
              database: database,
              messageId: ids[n],
              checkSession: check,
              beforeCommit: () async {
                check();
                if (!await canSend(chat)) {
                  throw StateError('Share target not writable');
                }
                check();
              },
              commitReceipt: () async {
                // ChatController runs this inside its message/media transaction.
                // A crash cannot leave a message without its receipt or vice versa.
                final updated = [...done]..[n] = true;
                await _writeReceipt(payload.id, {
                  ...receipt!,
                  'done': updated,
                  'complete': updated.every((d) => d),
                });
              },
            ),
            text: isText ? review.text : null,
            file: file == null ? null : _guardFile(file, check),
            caption: !isText && fileIndex == 0 ? review.caption : null,
          ),
          check,
        );
        done[n] = true;
        receipt['done'] = done;
        receipt['complete'] = done.every((d) => d);
        // Network failure is not import failure. The row now belongs to the
        // normal encrypted outbox; never create a second row to retry delivery.
        try {
          check();
          await chat.retryMessage(ids[n]);
        } catch (_) {
          // If the session closed, the next item stays staged. Already imported
          // messages retain the explicit send consent and normal outbox retry.
          check();
        }
      }
      await _cleanup(payload.id);
      return List.unmodifiable(ids);
    } finally {
      _busy[database] = false;
      _importing?.complete();
      _importing = null;
    }
  }

  /// Foreground reset only. Close first, let the current import observe the
  /// invalid lease, then clear native drafts before the new identity can open.
  Future<void> discardPending() async {
    gate.close();
    await _importing?.future;
    if (_busy[database] == true) {
      throw StateError('Another share importer active');
    }
    await draft.clear();
    final pending = await intake.pending();
    final prefix = 'share:receipt:$identity:';
    final receipts = await (database.select(
      database.backupState,
    )..where((s) => s.key.like('$prefix%'))).get();
    final dates = {
      for (final row in receipts)
        row.key.substring(prefix.length):
            jsonDecode(row.value)['createdAt'] as int,
      for (final payload in pending)
        payload.id: payload.createdAt.millisecondsSinceEpoch,
    };
    for (final entry in dates.entries) {
      final receipt = await _receipt(entry.key);
      await _writeReceipt(entry.key, {
        ...?receipt,
        'cancelled': true,
        'createdAt': entry.value,
      });
      await _cleanup(entry.key);
    }
  }

  Future<void> _cleanup(String id) async {
    // Native clear can fail. Keep the durable completed receipt so a new
    // process retries cleanup, not sending. Delete private review only last.
    await draft.clear(id);
    await intake.clear(id);
    final receipt = await _receipt(id);
    for (final messageId
        in (receipt?['ids'] as List? ?? const []).cast<String>()) {
      final message = await (database.select(
        database.messages,
      )..where((m) => m.id.equals(messageId))).getSingleOrNull();
      // A hard termination may leave a fully copied upload before its row
      // transaction. Delete only unreferenced reserved folders on discard/TTL.
      if (message == null) {
        await media.deleteLocal(MediaService.uploadFolder(messageId));
      }
    }
    await secrets.delete(_reviewKey(id));
  }

  /// Invoke before showing a chooser on restart. A failed native clear must not
  /// make an already imported or explicitly cancelled share appear unsent.
  Future<bool> cleanupCompleted(String id) async {
    final session = _session();
    final row = await _receipt(id);
    session.check();
    if (row?['complete'] != true && row?['cancelled'] != true) return false;
    await _cleanup(id);
    return true;
  }

  /// Cancellation discards only staged/uncommitted items, never sent messages.
  Future<void> cancel(String id) async {
    final session = _session();
    if (_busy[database] == true) {
      throw StateError('Share import already running');
    }
    _busy[database] = true;
    try {
      final receipt = await _receipt(id);
      session.check();
      await _writeReceipt(id, {
        'createdAt': DateTime.now().millisecondsSinceEpoch,
        ...?receipt,
        'cancelled': true,
      });
      await _cleanup(id);
    } finally {
      _busy[database] = false;
    }
  }

  /// Same lifetime as native staging, so interrupted private reviews and
  /// content-free receipt metadata do not accumulate forever.
  Future<void> pruneExpired({DateTime? now}) async {
    final session = _session();
    if (_busy[database] == true) return;
    _busy[database] = true;
    try {
      now ??= DateTime.now();
      await draft.prune(session, now);
      session.check();
      final prefix = 'share:receipt:$identity:';
      final rows = await (database.select(
        database.backupState,
      )..where((s) => s.key.like('$prefix%'))).get();
      session.check();
      final cutoff = now
          .subtract(const Duration(hours: 24))
          .millisecondsSinceEpoch;
      for (final row in rows) {
        final data = jsonDecode(row.value) as Map<String, dynamic>;
        if ((data['createdAt'] as int) > cutoff) continue;
        session.check();
        await _cleanup(row.key.substring(prefix.length));
        session.check();
        await (database.delete(
          database.backupState,
        )..where((s) => s.key.equals(row.key))).go();
      }
    } finally {
      _busy[database] = false;
    }
  }

  static PickedMedia _guardFile(PickedMedia source, void Function() check) {
    Stream<List<int>> stream() async* {
      check();
      await for (final chunk in source.openRead()) {
        check();
        yield chunk;
      }
      check();
    }

    return PickedMedia(
      name: source.name,
      mimeType: source.mimeType,
      path: source.path,
      length: source.length,
      read: source.readAsBytes,
      openRead: stream,
    );
  }

  static Future<PickedMedia> openNativeFile(SharedItem item) async {
    final file = XFile(item.path, name: item.name, mimeType: item.mime);
    if (await file.length() != item.size) {
      throw StateError('Shared file changed');
    }
    Stream<List<int>> measured() async* {
      var total = 0;
      await for (final chunk in file.openRead()) {
        total += chunk.length;
        if (total > item.size) throw StateError('Shared file changed');
        yield chunk;
      }
      if (total != item.size) throw StateError('Shared file changed');
    }

    return PickedMedia(
      name: item.name,
      mimeType: item.mime,
      path: item.path,
      length: file.length,
      read: file.readAsBytes,
      openRead: measured,
    );
  }
}

/// Regenerate from the original staged item on retry. Only the original
/// index and the resize choice enter the durable review.
Future<PickedMedia> resizedPhoto(PickedMedia source) async {
  if (await source.length() > 16 * 1024 * 1024) throw const FormatException();
  final fit = await prepareImageAttachment(
    await source.readAsBytes(),
    maxBytes: 1024 * 1024,
  );
  if (fit.bytes == null) throw const FormatException();
  return PickedMedia.bytes(
    '${source.name.split(".").first}.jpg',
    fit.bytes!,
    mimeType: 'image/jpeg',
  );
}

/// Only local import and read-only permission checks are replayed here, never
/// a delivery. Receipts stay durable; network delivery belongs to the outbox.
Future<T> withShareRateLimit<T>(
  Future<T> Function() action,
  void Function() check, {
  Future<void> Function(Duration) wait = Future<void>.delayed,
}) async {
  for (var attempt = 0; ; attempt++) {
    check();
    try {
      return await action();
    } on DioException catch (error) {
      if (error.response?.statusCode != 429 || attempt >= 3) rethrow;
      final seconds = int.tryParse(
        error.response?.headers.value('retry-after') ?? '',
      );
      // Production supplies delta-seconds. Missing/invalid headers wait a
      // whole API window instead of hammering the same exhausted limiter.
      final delay = Duration(
        seconds: seconds == null || seconds < 1 ? 60 : seconds,
      );
      if (delay > const Duration(minutes: 5)) rethrow;
      check();
      await wait(delay);
      check();
    }
  }
}

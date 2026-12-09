/// Wire format of read-state sync between the devices of ONE identity
/// (`type: read-state`), shared by the app and tests
/// (docs/superpowers/specs/2026-11-09-auto-resend-read-sync.md, part 2;
/// thread read state: docs/superpowers/specs/2026-12-09-spaces/arch-threads.md
/// section 4).
///
/// `v: 1` = the main timeline of a conversation, unchanged. `v: 2` = one
/// thread of a group conversation (`threadRoot`). WHY a new version and not
/// only an extra key: release 1.0.0 build 10 ignores unknown keys, so a
/// thread state with `v: 1` would lower the MAIN unread count of an old own
/// device. Its decoder rejects `v != 1`, so `v: 2` is dropped there silently.
///
/// WHY decoding never throws: the body comes from another device. An invalid
/// message decodes to null (the receiver acks and drops it).
library;

import 'dart:convert';

/// Message payload `type` of a read-state sync.
const readStateType = 'read-state';

/// Longest accepted conversation id (device and group ids are UUIDs, 36
/// characters).
const maxReadStateConversationLength = 64;

/// Longest accepted thread root (a message id), as `thread.root`.
const maxReadStateThreadRootLength = 64;

/// Largest accepted `readUpTo`: the largest integer a JSON number keeps
/// exactly in JavaScript (the web build decodes JSON there).
const maxReadUpTo = 9007199254740991;

/// "This identity has read [conversationId] (or the thread [threadRoot] in
/// it) up to [readUpTo]": the `createdAt` in ms since epoch of the newest
/// incoming message seen there.
class ReadStatePayload {
  const ReadStatePayload({
    required this.conversationId,
    required this.readUpTo,
    this.threadRoot,
  });

  final String conversationId;
  final int readUpTo;

  /// Root message id of a thread; null = the main timeline (`v: 1`).
  final String? threadRoot;

  /// Wire version the payload is sent with: 1 main timeline, 2 thread.
  int get version => threadRoot == null ? 1 : 2;

  /// The `body` string of the payload. Throws [ArgumentError] for values a
  /// receiver would drop, so a bug shows up at the sender.
  String encode() {
    if (!_validId(conversationId, maxReadStateConversationLength)) {
      throw ArgumentError.value(
        conversationId,
        'conversationId',
        'invalid conversation id',
      );
    }
    if (!_validReadUpTo(readUpTo)) {
      throw ArgumentError.value(
        readUpTo,
        'readUpTo',
        'not a positive ms value',
      );
    }
    final root = threadRoot;
    if (root == null) {
      // Byte for byte what every release since the read sync sends.
      return jsonEncode({
        'v': 1,
        'conversationId': conversationId,
        'readUpTo': readUpTo,
      });
    }
    if (!_validId(root, maxReadStateThreadRootLength)) {
      throw ArgumentError.value(root, 'threadRoot', 'invalid thread root');
    }
    return jsonEncode({
      'v': 2,
      'conversationId': conversationId,
      'threadRoot': root,
      'readUpTo': readUpTo,
    });
  }

  /// Parses a received `body`; null when it is not a valid read state (or
  /// a newer version this client does not know). A `v: 1` body never names
  /// a thread (a `threadRoot` key there is ignored, as release 1.0.0 build
  /// 10 ignores it); a `v: 2` body must name one.
  static ReadStatePayload? decode(Object? body) {
    if (body is! String || body.length > 1024) return null;
    Object? json;
    try {
      json = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (json is! Map) return null;
    final version = json['v'];
    if (version != 1 && version != 2) return null;
    final conversationId = json['conversationId'];
    final readUpTo = json['readUpTo'];
    if (conversationId is! String ||
        !_validId(conversationId, maxReadStateConversationLength)) {
      return null;
    }
    if (readUpTo is! int || !_validReadUpTo(readUpTo)) return null;
    if (version == 1) {
      return ReadStatePayload(
        conversationId: conversationId,
        readUpTo: readUpTo,
      );
    }
    final root = json['threadRoot'];
    if (root is! String || !_validId(root, maxReadStateThreadRootLength)) {
      return null;
    }
    return ReadStatePayload(
      conversationId: conversationId,
      readUpTo: readUpTo,
      threadRoot: root,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is ReadStatePayload &&
      other.conversationId == conversationId &&
      other.readUpTo == readUpTo &&
      other.threadRoot == threadRoot;

  @override
  int get hashCode => Object.hash(conversationId, readUpTo, threadRoot);

  @override
  String toString() => threadRoot == null
      ? 'ReadStatePayload($conversationId, $readUpTo)'
      : 'ReadStatePayload($conversationId#$threadRoot, $readUpTo)';
}

bool _validId(String id, int maxLength) =>
    id.trim().isNotEmpty && id.trim() == id && id.length <= maxLength;

bool _validReadUpTo(int value) => value > 0 && value <= maxReadUpTo;

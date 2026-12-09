/// Key messages of spaces (`type: space-key`, `type: space-key-request`):
/// control messages sent with `SendReliableMessageSilent` to each capable
/// device of ONE identity, never by fan-out
/// (docs/superpowers/specs/2026-12-09-spaces/arch-spaces-channels.md 5.4).
///
/// WHY decode is strict and returns null: a key message comes from another
/// member and carries key material. Anything that is not exactly the format
/// (counts, lengths, ids, a commitment that does not match its key) is
/// acknowledged and dropped. Decoding never makes a key usable: the receiver
/// still checks membership and the server-listed, signed commitment
/// (`verifySpaceKey`) before storing a key as `current`.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../crypto/space_crypto.dart';
import 'space_state.dart' show isCanonicalSpaceId;

/// Payload `type` carrying keys.
const spaceKeyType = 'space-key';

/// Payload `type` asking members for missing keys.
const spaceKeyRequestType = 'space-key-request';

/// Most entries in `keys` or `want`.
const maxSpaceKeyEntries = 64;

/// Longest accepted `body` in UTF-8 bytes (64 entries are about 9 KiB).
const maxSpaceKeyBodyBytes = 16 * 1024;

const _maxEpoch = 0x7fffffff;

bool _bodyFits(Object? body) =>
    body is String &&
    // Cheap character bound before the byte count.
    body.length <= maxSpaceKeyBodyBytes &&
    utf8.encode(body).length <= maxSpaceKeyBodyBytes;

Map? _decodeObject(Object? body) {
  if (!_bodyFits(body)) return null;
  try {
    final json = jsonDecode(body as String);
    return json is Map ? json : null;
  } on FormatException {
    return null;
  }
}

Uint8List? _bytes32(Object? value) {
  if (value is! String) return null;
  try {
    final bytes = base64Decode(value);
    return bytes.length == 32 ? bytes : null;
  } on FormatException {
    return null;
  }
}

bool _validEpoch(Object? epoch) =>
    epoch is int && epoch >= 1 && epoch <= _maxEpoch;

/// One key of a `space-key` message.
class SpaceKeyEntry {
  const SpaceKeyEntry({
    required this.scopeId,
    required this.epoch,
    required this.key,
    required this.commitment,
  });

  /// Space id (space key) or group id (private channel key).
  final String scopeId;
  final int epoch;
  final Uint8List key;
  final Uint8List commitment;

  Map<String, dynamic> toJson() => {
    'scopeId': scopeId,
    'epoch': epoch,
    'key': base64Encode(key),
    'commitment': base64Encode(commitment),
  };
}

class SpaceKeyPayload {
  const SpaceKeyPayload({required this.spaceId, required this.keys});

  final String spaceId;
  final List<SpaceKeyEntry> keys;

  /// The `body` string. Throws [ArgumentError] for a payload a receiver
  /// would drop, so a bug shows up at the sender.
  String encode() {
    final body = jsonEncode({
      'v': 1,
      'spaceId': spaceId,
      'keys': [for (final k in keys) k.toJson()],
    });
    if (decode(body) == null) {
      throw ArgumentError.value(keys.length, 'keys', 'not a valid space-key');
    }
    return body;
  }

  /// Parses a received `body`; null when it is not a valid `space-key`,
  /// including when any entry's commitment differs from the one recomputed
  /// from its key (a cheap self-check before any network call).
  static SpaceKeyPayload? decode(Object? body) {
    final json = _decodeObject(body);
    if (json == null || json['v'] != 1) return null;
    final spaceId = json['spaceId'];
    final rawKeys = json['keys'];
    if (!isCanonicalSpaceId(spaceId) || rawKeys is! List) return null;
    if (rawKeys.isEmpty || rawKeys.length > maxSpaceKeyEntries) return null;
    final keys = <SpaceKeyEntry>[];
    final seen = <String>{};
    for (final raw in rawKeys) {
      if (raw is! Map) return null;
      final scopeId = raw['scopeId'];
      final epoch = raw['epoch'];
      final key = _bytes32(raw['key']);
      final commitment = _bytes32(raw['commitment']);
      if (!isCanonicalSpaceId(scopeId) ||
          !_validEpoch(epoch) ||
          key == null ||
          commitment == null) {
        return null;
      }
      // One key per scope and epoch; two would be ambiguous.
      if (!seen.add('$scopeId/$epoch')) return null;
      final expected = computeSpaceKeyCommitment(
        scopeKey: key,
        spaceId: spaceId as String,
        scopeId: scopeId as String,
        epoch: epoch as int,
      );
      if (!constantTimeEquals(expected, commitment)) return null;
      keys.add(
        SpaceKeyEntry(
          scopeId: scopeId,
          epoch: epoch,
          key: key,
          commitment: commitment,
        ),
      );
    }
    return SpaceKeyPayload(spaceId: spaceId as String, keys: keys);
  }

  @override
  String toString() => 'SpaceKeyPayload($spaceId, ${keys.length} keys)';
}

/// One wanted key of a `space-key-request`.
class SpaceKeyWant {
  const SpaceKeyWant({required this.scopeId, required this.epoch});
  final String scopeId;
  final int epoch;

  Map<String, dynamic> toJson() => {'scopeId': scopeId, 'epoch': epoch};

  @override
  bool operator ==(Object other) =>
      other is SpaceKeyWant && other.scopeId == scopeId && other.epoch == epoch;

  @override
  int get hashCode => Object.hash(scopeId, epoch);
}

class SpaceKeyRequestPayload {
  const SpaceKeyRequestPayload({required this.spaceId, required this.want});

  final String spaceId;
  final List<SpaceKeyWant> want;

  /// The `body` string; throws [ArgumentError] when a receiver would drop it.
  String encode() {
    final body = jsonEncode({
      'v': 1,
      'spaceId': spaceId,
      'want': [for (final w in want) w.toJson()],
    });
    if (decode(body) == null) {
      throw ArgumentError.value(
        want.length,
        'want',
        'not a valid space-key-request',
      );
    }
    return body;
  }

  /// Parses a received `body`; null when invalid. Repeated entries collapse.
  static SpaceKeyRequestPayload? decode(Object? body) {
    final json = _decodeObject(body);
    if (json == null || json['v'] != 1) return null;
    final spaceId = json['spaceId'];
    final rawWant = json['want'];
    if (!isCanonicalSpaceId(spaceId) || rawWant is! List) return null;
    if (rawWant.isEmpty || rawWant.length > maxSpaceKeyEntries) return null;
    final want = <SpaceKeyWant>[];
    final seen = <SpaceKeyWant>{};
    for (final raw in rawWant) {
      if (raw is! Map) return null;
      final scopeId = raw['scopeId'];
      final epoch = raw['epoch'];
      if (!isCanonicalSpaceId(scopeId) || !_validEpoch(epoch)) return null;
      final w = SpaceKeyWant(scopeId: scopeId as String, epoch: epoch as int);
      if (seen.add(w)) want.add(w);
    }
    return SpaceKeyRequestPayload(spaceId: spaceId as String, want: want);
  }
}

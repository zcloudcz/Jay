// Push data v2 (arch-private-push.md 3.2, 5, 6.2): a push from the gateway
// carries no type and no conversation id in clear, only
// `{"v":"2","d":"<encrypted>"}` (alerts) or
// `{"v":"2","k":"ring"|"cancel","callId","d"}` (Android ring data, iOS VoIP).
// This decoder turns any push data map into the v1 shape the existing
// handlers know (`type`, `conversationId`, `callId`, `v`), so routing,
// ringing and the foreground hooks stay one code path for v1 and v2.

import 'package:calltype_core/crypto/push_seal.dart';

import 'push_key_store.dart';

/// The v2 ring kinds (`k`) and the v1 `type` each continues as.
const _ringTypes = {'ring': 'incoming_call', 'cancel': 'call_cancelled'};

/// What a push says, after decryption. Router wiring of the target is the
/// UI's job; this is only the decoded data.
class DecodedPush {
  const DecodedPush({
    required this.version,
    this.type,
    this.conversationId,
    this.callId,
    this.readable = true,
    this.extra = const {},
  });

  /// 1 (legacy data in clear) or 2 (encrypted `d`).
  final int version;

  /// `message`, `group_message`, `incoming_call`, `channel_post`,
  /// `call_cancelled`, ... Null when a v2 alert could not be decrypted.
  final String? type;
  final String? conversationId;

  /// The one-time call id of a ring or cancel push.
  final String? callId;

  /// False when `d` could not be decrypted (no key, key lost, tampered):
  /// the notification still shows; a tap opens the chat list (6.2).
  final bool readable;

  /// Other string keys of a v1 push, passed through unchanged.
  final Map<String, String> extra;

  /// The v1-shaped data map for the existing handlers. Never contains `d`
  /// or `k`. An unreadable v2 alert is `{"v":"2"}`: no type, so routing
  /// falls back to the chat list and no hook acts on it.
  Map<String, String> toData() => {
    ...extra,
    'type': ?type,
    'conversationId': ?conversationId,
    'callId': ?callId,
    'v': '$version',
  };
}

/// Decodes push data maps with the device's push key. Never throws.
class PushDataDecoder {
  PushDataDecoder(this._keys);

  /// Null on builds or platforms without sealed push: v2 data is then
  /// always unreadable (a ring still rings from its clear call id).
  final PushKeyStore? _keys;

  static bool isV2(Map<String, Object?> data) {
    final v = data['v'];
    return v == '2' || v == 2;
  }

  Future<DecodedPush> decode(Map<String, Object?> data) async {
    if (!isV2(data)) {
      return DecodedPush(
        version: 1,
        type: _string(data['type']),
        conversationId: _string(data['conversationId']),
        callId: _string(data['callId']),
        extra: {
          for (final e in data.entries)
            if (e.value is String &&
                !const {
                  'type',
                  'conversationId',
                  'callId',
                  'v',
                }.contains(e.key))
              e.key: e.value as String,
        },
      );
    }
    final inner = await _decrypt(data['d']);
    final kind = data['k'];
    if (kind is String && _ringTypes.containsKey(kind)) {
      final type = _ringTypes[kind]!;
      // The clear call id rings and cancels without the key (6.2). The
      // encrypted part may only ADD the conversation, and only when it is
      // about the same call: a mismatching `d` is ignored, not trusted.
      final callId = _string(data['callId']);
      final sameCall =
          inner != null && inner.callId == callId && inner.type == type;
      return DecodedPush(
        version: 2,
        type: callId == null ? null : type,
        callId: callId,
        conversationId: sameCall ? inner.conversationId : null,
        readable: sameCall,
      );
    }
    if (inner == null) {
      return const DecodedPush(version: 2, readable: false);
    }
    return DecodedPush(
      version: 2,
      type: inner.type,
      conversationId: inner.conversationId,
      callId: inner.callId,
    );
  }

  /// [decode] in the v1 map shape. v1 data is passed through exactly as it
  /// came (only its string entries), so the legacy path is unchanged.
  Future<Map<String, String>> decodeData(Map<String, Object?> data) async {
    if (!isV2(data)) {
      return {
        for (final e in data.entries)
          if (e.value is String) e.key: e.value as String,
      };
    }
    return (await decode(data)).toData();
  }

  Future<PushData?> _decrypt(Object? d) async {
    if (d is! String || d.isEmpty) return null;
    try {
      final key = await _keys?.read();
      if (key == null) return null;
      return await PushDataCipher(key).decrypt(d);
    } catch (_) {
      return null;
    }
  }

  static String? _string(Object? value) =>
      value is String && value.isNotEmpty ? value : null;
}

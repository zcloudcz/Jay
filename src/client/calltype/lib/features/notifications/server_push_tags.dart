// The Android tag(s) of the generic notification the OS shows for a server
// push of one conversation (spec 2026-12-19-background-sync, "replace the
// generic"). Cancelling it needs the exact tag, and there are two shapes:
//  - direct FCM (PushPayloads.Fcm): the conversation id itself;
//  - through the sealed gateway (GatewayPayloads): the per-device collapse
//    value, HMAC(pushKey, "collapse|" + conversation id), so Google never
//    sees the id. Cancelling by the id alone left the generic notification
//    next to the decrypted one for every gateway device.
// A device may have been registered either way (and re-registered), so
// both are named; cancelling a tag that is not shown does nothing.

import 'package:calltype_core/crypto/push_seal.dart';

import '../../core/network/push/push_key_store.dart';

Future<List<String>> serverPushTags(
  String conversationId,
  PushKeyStore? keys,
) async {
  final tags = <String>{conversationId};
  try {
    final key = await keys?.read();
    if (key != null) {
      // The server hashes the id as it stores it (lower case); the app's
      // spelling is added in case the two differ.
      tags.add(pushCollapse(key, conversationId.toLowerCase()));
      tags.add(pushCollapse(key, conversationId));
    }
  } on Object {
    // Without the key only the direct tag can be named.
  }
  return tags.toList();
}

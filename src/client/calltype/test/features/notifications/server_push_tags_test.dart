// Which Android tag names the generic notification of a server push (spec
// 2026-12-19-background-sync): the conversation id on the direct FCM path,
// the per-device collapse value through the sealed gateway.
import 'dart:typed_data';

import 'package:calltype/core/network/push/push_key_store.dart';
import 'package:calltype/features/notifications/server_push_tags.dart';
import 'package:calltype_core/crypto/push_seal.dart';
import 'package:flutter_test/flutter_test.dart';

class _Keys implements PushKeyStore {
  _Keys(this.key, {this.broken = false});
  final Uint8List? key;
  final bool broken;

  @override
  Future<Uint8List?> read() async =>
      broken ? throw StateError('keystore') : key;

  @override
  Future<void> write(Uint8List key) async {}
}

void main() {
  const conversation = '3F2B7C1E-9a4d-4c55-8f10-6d2e1a7b9c01';
  final key = Uint8List.fromList(List.generate(32, (i) => i + 1));

  test('direct payload: the conversation id is the tag', () async {
    expect(await serverPushTags(conversation, null), [conversation]);
    expect(await serverPushTags(conversation, _Keys(null)), [conversation]);
  });

  test('gateway payload: the collapse value under the push key, for the id '
      'as the server spells it', () async {
    final tags = await serverPushTags(conversation, _Keys(key));
    expect(tags, contains(conversation));
    expect(tags, contains(pushCollapse(key, conversation.toLowerCase())));
    expect(tags.toSet(), hasLength(tags.length));
    // Per device: another key names another tag.
    final other = Uint8List.fromList(List.filled(32, 9));
    expect(
      tags,
      isNot(contains(pushCollapse(other, conversation.toLowerCase()))),
    );
  });

  test('an unreadable key store still names the direct tag', () async {
    expect(await serverPushTags(conversation, _Keys(key, broken: true)), [
      conversation,
    ]);
  });
}

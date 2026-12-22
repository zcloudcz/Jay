import 'dart:async';
import 'dart:convert';

import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:drift/drift.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:calltype/features/chat/data_images.dart';
import 'package:image/image.dart' as img;

import '../../helpers/test_device.dart';

void main() {
  late TestDevice alice;
  late TestDevice bob;
  late MessageInboxService inbox;
  late StreamController<Map<String, dynamic>> transport;
  late List<String> acks;
  late List<Object> errors;

  setUp(() async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    alice = await TestDevice.create('alice');
    bob = await TestDevice.create('bob');
    transport = StreamController<Map<String, dynamic>>();
    acks = [];
    errors = [];
    inbox = MessageInboxService(
      database: bob.db,
      sessionManager: bob.sessions,
      directory: () => bob.directory,
      incomingMessages: transport.stream,
      acknowledge: (_, id) async => acks.add(id),
    );
    inbox.errors.listen(errors.add);
    inbox.start();
    await alice.sessions.initiateSession(bob.id, await bob.keyBundle());
  });
  tearDown(() async {
    await inbox.dispose();
    await transport.close();
    await alice.close();
    await bob.close();
  });

  Future<void> deliver(
    String id,
    String body, {
    String type = 'text',
    String? editOf,
  }) async {
    final envelope = await alice.sessions.encryptMessage(
      bob.id,
      jsonEncode({
        'v': 1,
        'id': id,
        'groupId': null,
        'type': type,
        'body': body,
        'editOf': ?editOf,
        'createdAt': DateTime.now().toUtc().toIso8601String(),
      }),
    );
    transport.add({
      'messageId': id,
      'senderId': alice.id,
      'groupId': null,
      'encryptedBody': base64Encode(utf8.encode(envelope)),
    });
    await Future<void>.delayed(Duration.zero);
    await MessageProcessingQueue.forDatabase(bob.db).run(() async {});
  }

  test(
    'old-bot text and edits preserve inline images for the bounded renderer',
    () async {
      final png = img.encodePng(img.Image(width: 20, height: 20));
      final original = 'hi ![plot](data:image/png;base64,${base64Encode(png)})';
      await deliver('original', original);
      expect(
        (await bob.db.select(bob.db.messages).get()).single.body,
        original,
      );
      final saved = (await bob.db.select(bob.db.messages).get()).single.body!;
      expect(splitDataImages(saved)!.singleWhere((p) => p.isImage).image, png);
      await deliver(
        'edited',
        'new $original',
        type: 'edit',
        editOf: 'original',
      );
      expect(
        (await bob.db.select(bob.db.messages).get()).single.body,
        'new $original',
      );
      expect(acks, ['original', 'edited']);
      expect(errors, isEmpty);
    },
  );

  test('remote image markdown stays unchanged', () async {
    const text = '![image](https://example.test/a.png)';
    await deliver('remote', text);
    expect((await bob.db.select(bob.db.messages).get()).single.body, text);
    expect(errors, isEmpty);
  });
}

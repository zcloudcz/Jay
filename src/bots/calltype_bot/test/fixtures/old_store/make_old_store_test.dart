// Generates the old-store fixture with the PREVIOUS runtime (README.md):
//   OUT=<dir> dart test test/fixtures/old_store/make_old_store_test.dart
// in a checkout of that commit (copy this file and fixture_user.dart there).
// Not a test of this runtime: it skips unless OUT is set.
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:test/test.dart';

import '../../helpers.dart';
import 'fixture_user.dart';

const aliceId = '00000000-0000-4000-8000-00000000000a';
const groupId = '00000000-0000-4000-8000-0000000000c0';
const aliceHandle = 'CT-AAAA-0001';

void main() {
  final out = Platform.environment['OUT'];
  test(
    'make the old store',
    skip: out == null ? 'OUT not set' : null,
    () async {
      final dir = Directory(out!)..createSync(recursive: true);
      final api = await FakeApi.start();
      final hub = FakeHub();
      final alice = await FixtureUser.open(aliceId, dir);
      api.keyBundles[aliceId] = await alice.keys.getSignedIdentityBundle();
      api.handles[aliceHandle] = aliceId;
      final bot = await CallTypeBot.start(
        apiBaseUrl: api.url,
        storePath: '${dir.path}/bot.store',
        storeKeyBase64: testStoreKey,
        displayName: 'Hermes',
        transportFactory: (_, _) => hub,
        log: (_) {},
        sendRetryDelay: Duration.zero,
      );
      api.groups[groupId] = [aliceId, bot.deviceId];
      api.memberFields[aliceId] = {'role': 'admin'};
      api.groupDetails[groupId] = {
        'groupId': groupId,
        'botTalk': {'mode': 'off'},
        'topic': {
          'version': 3,
          'updatedBy': aliceId,
          'updatedAt': DateTime.now().toUtc().toIso8601String(),
        },
      };
      final seen = <String>[];
      await bot.onMessage((m) async => seen.add(m.text));
      final bundle = api.botBundle;
      hub.deliver(
        await alice.messageTo(
          bot.deviceId,
          bundle,
          'hello before the upgrade',
          messageId: 'old-msg-1',
        ),
      );
      hub.deliver(
        await alice.messageTo(
          bot.deviceId,
          bundle,
          jsonEncode({'topic': 'Plan the release', 'version': 3}),
          messageId: 'old-topic-1',
          groupId: groupId,
          extra: {'type': groupTopicType},
        ),
      );
      await until(() => hub.calls('AcknowledgeMessage').length == 2);
      await until(() => seen.length == 1);
      // The topic is stored in the group's queue; wait until it is readable.
      for (var i = 0; i < 200 && (await bot.groupTopic(groupId)) == null; i++) {
        bot.invalidateGroups();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final sent = await bot.sendForm(
        to: aliceHandle,
        form: FormRequest.create(
          id: 'lunch',
          title: 'Lunch',
          fields: const [
            BotFormField(
              id: 'pick',
              label: 'Pick',
              type: FormFieldType.choice,
              options: ['pizza', 'sushi'],
              required: true,
            ),
          ],
        ),
      );
      await bot.writeBridgeState('announced:$groupId', '3');
      await File('${dir.path}/meta.json').writeAsString(
        jsonEncode({
          'formMessageId': sent.messageId,
          'formId': sent.form.id,
          'deviceId': bot.deviceId,
          'handle': bot.handle,
        }),
      );
      await bot.close();
      await alice.close();
      await api.close();
    },
  );
}

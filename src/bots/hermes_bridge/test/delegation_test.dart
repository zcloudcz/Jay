import 'dart:async';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:hermes_bridge/hermes_bridge.dart';
import 'package:test/test.dart';

import '../../calltype_bot/test/helpers.dart';

/// hermes_bridge in delegation mode `signed` (arch-delegation.md 4.2): a
/// grantee with `chat` gets turns, approvals need `approve` (AC-C3), a
/// revocation stops the next message, the second ALLOWED_HANDLES entry has
/// no access (AC-C11).
void main() {
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser alice; // root owner
  late FakeUser second;
  late FakeUser x;
  late CallTypeBot bot;
  late StreamController<HermesEvent> turn;
  final prompts = <String>[];
  final approvals = <(String, String, String)>[];
  final logs = <String>[];

  Stream<HermesEvent> stream(String text, {required String conversationId}) {
    prompts.add(text);
    turn = StreamController<HermesEvent>();
    return turn.stream;
  }

  setUp(() async {
    prompts.clear();
    approvals.clear();
    logs.clear();
    dir = await Directory.systemTemp.createTemp('hermes_delegation');
    api = await FakeApi.start();
    hub = FakeHub();
    turn = StreamController<HermesEvent>();
    alice = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    second = await FakeUser.create('00000000-0000-4000-8000-00000000000b');
    x = await FakeUser.create('00000000-0000-4000-8000-00000000000c');
    for (final u in [alice, second, x]) {
      api.keyBundles[u.id] = await u.keyBundle();
    }
    api.profiles[x.id] = {
      'deviceId': x.id,
      'userHandle': 'CT-XXXX-0003',
      'isBot': false,
    };
    api.handles['CT-AAAA-0001'] = alice.id;
    api.handles['CT-BBBB-0002'] = second.id;
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
    );
    await runBridge(
      bot,
      ackReactions: false,
      allowedHandles: {'CT-AAAA-0001', 'CT-BBBB-0002'},
      stream: stream,
      approve: (run, request, choice) async =>
          approvals.add((run, request, choice)),
      progress: ProgressSettings.never,
      delegationSettings: const {},
      log: logs.add,
    );
    await enrollOwner(bot.delegation, alice, 'CT-AAAA-0001');
  });

  tearDown(() async {
    // Not awaited: a controller nobody listened to never completes close.
    if (!turn.isClosed) unawaited(turn.close());
    await bot.close();
    for (final u in [alice, second, x]) {
      await u.close();
    }
    await api.close();
    await dir.delete(recursive: true);
  });

  int acks() => hub.calls('AcknowledgeMessage').length;

  Future<void> say(
    FakeUser from,
    String text, {
    Map<String, dynamic> extra = const {},
    bool wait = true,
  }) async {
    final before = acks();
    hub.deliver(
      await from.messageTo(bot.deviceId, api.botBundle, text, extra: extra),
    );
    if (wait) await until(() => acks() == before + 1);
  }

  var read = 0;
  Future<List<Map<String, dynamic>>> inboxOf(FakeUser user) async {
    final out = <Map<String, dynamic>>[];
    final sends = hub.calls('SendReliableDirectFanout');
    for (final call in sends.skip(read)) {
      final body = (call[3] as Map<String, String>)[user.id];
      if (body != null) out.add(await user.readPayload(bot.deviceId, body));
    }
    read = sends.length;
    return out;
  }

  test(
    'legacy: both allowed handles are owners, X is nobody (AC-C5)',
    () async {
      await say(x, 'hi');
      expect(prompts, isEmpty);
    },
  );

  test('signed: chat without approve cannot press an approval; with '
      'approve it can; revocation stops the next message', () async {
    await applySignedList(bot.delegation, alice, [
      identityGrant(x.id, {BotScope.chat}),
    ], version: 1);
    await say(second, 'me?');
    expect(prompts, isEmpty);

    read = 0;
    await say(x, 'clean', wait: false);
    await until(() => prompts.isNotEmpty);
    expect(prompts.single, contains('[from CT-XXXX-0003]'));
    turn.add(
      const HermesApprovalRequest(
        runId: 'run',
        requestId: 'req',
        command: 'rm -rf build',
      ),
    );
    await until(() => hub.calls('SendReliableDirectFanout').isNotEmpty);
    final request = (await inboxOf(x)).single;
    final once = ((request['actions'] as List).first as Map)['id'] as String;
    final press = {
      'replyTo': {
        'id': request['id'],
        'senderId': bot.deviceId,
        'preview': 'x',
      },
      'action': {'messageId': request['id'], 'id': once},
    };
    await say(x, 'Approve once', extra: press, wait: false);
    await until(() => hub.calls('SendReliableDirectFanout').length == 2);
    expect((await inboxOf(x)).single['body'], approvalOwnerOnlyNotice);
    expect(approvals, isEmpty);

    await applySignedList(bot.delegation, alice, [
      identityGrant(x.id, {BotScope.chat, BotScope.approve}),
    ], version: 2);
    await say(x, 'Approve once', extra: press, wait: false);
    await until(() => approvals.isNotEmpty);
    expect(approvals.single, ('run', 'req', 'once'));
    turn.add(const HermesCompleted('Cleaned.'));
    await turn.close();

    await applySignedList(bot.delegation, alice, const [], version: 3);
    final before = prompts.length;
    await say(x, 'more');
    expect(prompts.length, before);
  });
}

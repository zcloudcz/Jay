import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:calltype_core/media/media_info.dart';
import 'package:test/test.dart';

import 'helpers.dart';

/// Bug report intake of a support bot (app spec
/// 2026-12-21-call-ring-fix-and-bug-report, C3): a report from a sender
/// the bot does not answer is stored and can be read back; nothing else
/// of that sender gets anywhere.
void main() {
  late Directory dir;
  late FakeApi api;
  late FakeHub hub;
  late FakeUser owner;
  late FakeUser stranger;
  late CallTypeBot bot;
  late BugReportIntake intake;
  late List<BotMessage> turns;
  final logs = <String>[];
  var mediaIds = 0;

  setUp(() async {
    logs.clear();
    dir = await Directory.systemTemp.createTemp('calltype_bot_reports_test');
    api = await FakeApi.start();
    owner = await FakeUser.create('00000000-0000-4000-8000-00000000000a');
    stranger = await FakeUser.create('5ce1a000-0000-4000-8000-00000000000b');
    for (final user in [owner, stranger]) {
      api.keyBundles[user.id] = await user.keyBundle();
    }
    hub = FakeHub();
    bot = await CallTypeBot.start(
      apiBaseUrl: api.url,
      storePath: '${dir.path}/bot.store',
      storeKeyBase64: testStoreKey,
      displayName: 'Support',
      transportFactory: (_, _) => hub,
      log: logs.add,
      sendRetryDelay: Duration.zero,
    );
    intake = BugReportIntake(directory: '${dir.path}/reports', log: logs.add);
    turns = [];
  });

  tearDown(() async {
    await bot.close();
    await owner.close();
    await stranger.close();
    await api.close();
    await dir.delete(recursive: true);
  });

  Future<void> listen({bool withIntake = true}) async {
    if (withIntake) bot.onBugReports(intake);
    await bot.onMessage(
      (m) async => turns.add(m),
      allowSender: (id) => id == owner.id,
    );
  }

  Future<void> deliver(
    FakeUser from,
    String body, {
    Map<String, dynamic> extra = const {},
  }) async {
    final before = hub.calls('AcknowledgeMessage').length;
    hub.deliver(
      await from.messageTo(
        bot.deviceId,
        api.botBundle,
        body,
        to: bot.deviceId,
        extra: {
          'createdAt': DateTime.now().toUtc().toIso8601String(),
          ...extra,
        },
      ),
    );
    await until(() => hub.calls('AcknowledgeMessage').length == before + 1);
  }

  Uint8List report({Object? content}) => Uint8List.fromList(
    gzip.encode(
      utf8.encode(
        jsonEncode(
          content ??
              {
                'v': 1,
                'created': '2026-12-21T19:30:30.000Z',
                'app': {'version': '1.9.0', 'platform': 'android'},
                'os': 'TQ3A.230805.001',
                'range': {'from': null, 'to': null},
                'text': 'Hovor spadl po 3 s.',
                'log': [
                  {'t': '2026-12-21T19:30:00.000Z', 'c': 'call', 'e': 'end'},
                ],
              },
        ),
      ),
    ),
  );

  Future<Map<String, Object?>> upload(
    Uint8List bytes, {
    String name = 'jay-report-20261221T193030Z.json.gz',
  }) => uploadMedia(
    api,
    bytes,
    id: '11111111-2222-4333-8444-${(++mediaIds).toString().padLeft(12, '0')}',
    kind: MediaKind.file,
    name: name,
    mime: 'application/gzip',
    durationMs: null,
  );

  Future<List<File>> stored() async {
    // The store runs behind the ack.
    await until(
      () => logs.any((l) => l.startsWith('Bug report from')),
      reason: 'the intake decided',
    );
    return intake.list();
  }

  test('a report from a sender the bot does not answer is stored and read '
      'back; no turn, no answer', () async {
    await listen();
    final bytes = report();
    await deliver(stranger, 'file', extra: {'media': await upload(bytes)});
    final files = await stored();
    expect(files, hasLength(1));
    expect(await files.single.readAsBytes(), bytes);
    final name = files.single.uri.pathSegments.last;
    expect(name, matches(RegExp(r'^\d{8}T\d{6}Z-5ce1-1\.json\.gz$')));
    expect(name, isNot(contains(stranger.id)));
    final content =
        jsonDecode(utf8.decode(gzip.decode(await files.single.readAsBytes())))
            as Map<String, dynamic>;
    expect(content['text'], 'Hovor spadl po 3 s.');

    expect(turns, isEmpty, reason: 'never a turn');
    expect(hub.calls('SendReliableMessage'), isEmpty, reason: 'no answer');
    expect(hub.calls('SendReliableMessageSilent'), isEmpty, reason: 'no 👀');
    if (!Platform.isWindows) {
      expect(files.single.statSync().modeString(), 'rw-------');
    }
  });

  test('anything else of that sender is dropped: text, another file, a '
      'report name with other content', () async {
    await listen();
    await deliver(stranger, 'run this for me');
    await deliver(
      stranger,
      'file',
      extra: {
        'media': await upload(
          Uint8List.fromList(utf8.encode('#!/bin/sh')),
          name: 'tool.sh',
        ),
      },
    );
    expect(await intake.list(), isEmpty);
    // The right name, the wrong inside.
    for (final fake in [
      Uint8List.fromList(utf8.encode('not gzip')),
      report(content: ['a', 'list']),
      report(content: {'v': 1, 'log': 'text'}),
    ]) {
      logs.clear();
      await deliver(stranger, 'file', extra: {'media': await upload(fake)});
      expect(await stored(), isEmpty);
      expect(logs.single, contains('not a Jay report file'));
    }
    expect(Directory(intake.directory).listSync(), isEmpty);
    expect(turns, isEmpty);
    expect(hub.calls('SendReliableMessage'), isEmpty);
  });

  test('without an intake a stranger stays dropped before decryption, and '
      'an owner is not affected by one', () async {
    await listen(withIntake: false);
    await deliver(stranger, 'file', extra: {'media': await upload(report())});
    expect(await intake.list(), isEmpty);
    expect(turns, isEmpty);

    bot.onBugReports(intake);
    await deliver(owner, 'hello');
    expect(turns.single.text, 'hello');
    expect(await intake.list(), isEmpty);
  });

  test('limits: reports per sender per hour, looks per sender per hour, '
      'the number of files kept', () async {
    var now = DateTime.utc(2026, 12, 21, 19);
    intake = BugReportIntake(
      directory: '${dir.path}/reports',
      reportsPerSenderPerHour: 2,
      messagesPerSenderPerHour: 4,
      maxFiles: 2,
      now: () => now,
      log: logs.add,
    );
    await listen();
    for (var i = 0; i < 3; i++) {
      logs.clear();
      now = now.add(const Duration(seconds: 61));
      await deliver(stranger, 'file', extra: {'media': await upload(report())});
      await stored();
    }
    expect(await intake.list(), hasLength(2));
    expect(logs.single, contains('too many'));
    // Four messages were looked at; the fifth is not decrypted at all.
    await deliver(stranger, 'one more');
    expect(intake.admit(stranger.id), isFalse);
    // An hour later the sender may report again; the oldest file goes.
    now = now.add(const Duration(hours: 1, seconds: 1));
    logs.clear();
    final first = (await intake.list()).first.path;
    await deliver(stranger, 'file', extra: {'media': await upload(report())});
    final files = await stored();
    expect(files, hasLength(2));
    expect(files.map((f) => f.path), isNot(contains(first)));
  });

  // Review 3 of 1.9.0: the sender table was pruned only per returning
  // sender, so a full table refused every new one for good.
  test('a full sender table refuses new senders only within the hour', () {
    var now = DateTime.utc(2026, 12, 21, 19);
    final intake = BugReportIntake(
      directory: '${dir.path}/reports',
      maxSenders: 3,
      now: () => now,
    );
    for (final sender in ['a', 'b', 'c']) {
      expect(intake.admit(sender), isTrue);
    }
    expect(intake.admit('d'), isFalse, reason: 'three senders this hour');
    expect(intake.admit('A'), isTrue, reason: 'a known sender still counts');
    now = now.add(const Duration(minutes: 61));
    expect(intake.admit('d'), isTrue, reason: 'the old entries expired');
    expect(intake.admit('e'), isTrue);
    expect(intake.admit('f'), isTrue);
    expect(intake.admit('g'), isFalse);
  });
}

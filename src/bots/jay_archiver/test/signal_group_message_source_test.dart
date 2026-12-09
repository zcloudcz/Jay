import 'dart:convert';

import 'package:calltype_core/crypto/key_manager.dart';
import 'package:calltype_core/crypto/session_manager.dart';
import 'package:calltype_core/network/signalr_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/secret_store.dart';
import 'package:calltype_core/storage/drift_protocol_store.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/native.dart';
import 'package:jay_archiver/jay_archiver.dart';
import 'package:test/test.dart';

import 'helpers.dart';

class _MemoryStore extends SecretStore {
  final _values = <String, String>{};
  @override
  Future<String?> read(String key) async => _values[key];
  @override
  Future<void> write(String key, String value) async => _values[key] = value;
  @override
  Future<void> delete(String key) async => _values.remove(key);
}

void main() {
  late FakeHub hub;
  late SignalRClient signalR;
  late SessionManager archiverSessions;
  late KeyManager archiverKeys;
  late FakeUser alice;
  late SignalGroupMessageSource source;
  final logs = <String>[];

  setUp(() async {
    hub = FakeHub();
    final db = AppDatabase(NativeDatabase.memory());
    archiverKeys = KeyManager(secureStorage: _MemoryStore());
    archiverSessions = SessionManager(store: DriftProtocolStore(db), keyManager: archiverKeys);
    signalR = SignalRClient(
      baseUrl: 'http://unused',
      deviceId: 'archiver',
      transportFactory: (_, _) => hub,
    );
    await signalR.connect();
    alice = await FakeUser.create('alice');
    logs.clear();
    source = SignalGroupMessageSource(
      signalR: signalR,
      sessions: archiverSessions,
      log: logs.add,
    );
  });

  tearDown(() async {
    signalR.close();
    await alice.close();
  });

  test('decrypts a text group message into archivable metadata', () async {
    const body = 'the secret plaintext marker';
    final data = await alice.messageTo(
      'archiver',
      {...await archiverKeys.getSignedIdentityBundle()},
      body,
      groupId: 'g1',
    );

    final events = source.messages;
    final first = events.first;
    hub.deliver(data);
    final event = await first;

    expect(event.groupId, 'g1');
    expect(event.senderId, 'alice');
    expect(event.kind, 'text');
    expect(event.sizeBytes, utf8.encode(body).length);
    expect(event.contentHashHex, crypto.sha256.convert(utf8.encode(body)).toString());
  });

  test('spaces keys (thread, ask, run, mentions) are ignored: archived exactly '
      'like a plain text message (package S18)', () async {
    // Business groups have no threads (arch-threads.md section 5), but an
    // old or a newer client may still send the additive keys; the archive
    // keeps the same metadata and never stores the extra structure.
    const body = 'thread reply';
    final bundle = {...await archiverKeys.getSignedIdentityBundle()};
    final events = <IncomingGroupMessage>[];
    final sub = source.messages.listen(events.add);
    hub.deliver(await alice.messageTo('archiver', bundle, body, groupId: 'g1'));
    hub.deliver(
      await alice.messageTo(
        'archiver',
        bundle,
        body,
        groupId: 'g1',
        extra: {
          'thread': {'v': 1, 'root': 'r-1', 'participants': ['alice']},
          'ask': {'v': 1, 'question': 'q', 'query': '', 'count': 0},
          'run': {'bot': 'b', 'model': 'opus'},
          'mentions': ['archiver'],
        },
      ),
    );
    await Future.doWhile(() async {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      return events.length < 2;
    }).timeout(const Duration(seconds: 10));
    await sub.cancel();
    final plain = events[0];
    final threaded = events[1];
    expect(threaded.kind, plain.kind);
    expect(threaded.sizeBytes, plain.sizeBytes);
    expect(threaded.contentHashHex, plain.contentHashHex);
    expect(threaded.groupId, 'g1');
    expect(logs.join('\n'), isNot(contains('r-1')));
  });

  test('1:1 (non-group) messages are dropped: acked, never decrypted or emitted', () async {
    final data = await alice.messageTo(
      'archiver',
      {...await archiverKeys.getSignedIdentityBundle()},
      'hi',
      groupId: 'g1',
    )
      ..['groupId'] = null; // simulate a direct message

    var sawEvent = false;
    final sub = source.messages.listen((_) => sawEvent = true);
    hub.deliver(data);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await sub.cancel();

    expect(sawEvent, isFalse);
    // Acked so the server stops redelivering it — anyone can address a direct
    // message to the auditor's device id.
    expect(hub.calls('AcknowledgeMessage'), hasLength(1));
  });

  test('undecryptable messages are logged by id only, never emitted', () async {
    final garbage = {
      'senderId': 'alice',
      'messageId': 'bad-1',
      'groupId': 'g1',
      'encryptedBody': 'not-valid-base64-envelope!!',
    };

    var sawEvent = false;
    final sub = source.messages.listen((_) => sawEvent = true);
    hub.deliver(garbage);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await sub.cancel();

    expect(sawEvent, isFalse);
    expect(logs, hasLength(1));
    expect(logs.single, contains('bad-1'));
  });

  test('attachment sizeBytes reflects the decoded file, not the JSON envelope', () async {
    final fileBytes = List<int>.generate(1000, (i) => i % 256);
    final envelope = jsonEncode({'name': 'a.bin', 'data': base64Encode(fileBytes)});
    final data = await alice.messageTo(
      'archiver',
      {...await archiverKeys.getSignedIdentityBundle()},
      envelope,
      groupId: 'g1',
      type: 'file',
    );

    final first = source.messages.first;
    hub.deliver(data);
    final event = await first;

    expect(event.kind, 'attachment');
    expect(event.sizeBytes, fileBytes.length);
    expect(event.contentHashHex, crypto.sha256.convert(utf8.encode(envelope)).toString());
  });

  group('call-event (H1)', () {
    Map<String, dynamic> callEventBody({
      String callId = 'c1',
      String role = 'caller',
      String peerDeviceId = 'bob',
      String startedAt = '2026-09-18T12:00:00.000Z',
      String? endedAt = '2026-09-18T12:05:00.000Z',
      String media = 'audio',
      String outcome = 'completed',
    }) => {
      'callId': callId,
      'role': role,
      'peerDeviceId': peerDeviceId,
      'startedAt': startedAt,
      'endedAt': endedAt,
      'media': media,
      'outcome': outcome,
    };

    Future<Map<String, dynamic>> deliverCallEvent(Map<String, dynamic> details) async => alice.messageTo(
      'archiver',
      {...await archiverKeys.getSignedIdentityBundle()},
      jsonEncode(details),
      groupId: 'g1',
      type: 'call-event',
    );

    test('valid call-event is archived as call-metadata with matching hash/size', () async {
      final body = jsonEncode(callEventBody());
      final data = await deliverCallEvent(callEventBody());

      final first = source.messages.first;
      hub.deliver(data);
      final event = await first;

      expect(event.kind, 'call-metadata');
      expect(event.detailsJson, body);
      expect(event.sizeBytes, utf8.encode(body).length);
      expect(event.contentHashHex, crypto.sha256.convert(utf8.encode(body)).toString());
    });

    test('unknown key is rejected, not emitted', () async {
      final details = callEventBody()..['extra'] = 'nope';
      final data = await deliverCallEvent(details);

      var sawEvent = false;
      final sub = source.messages.listen((_) => sawEvent = true);
      hub.deliver(data);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await sub.cancel();

      expect(sawEvent, isFalse);
    });

    test('missing key is rejected, not emitted', () async {
      final details = callEventBody()..remove('outcome');
      final data = await deliverCallEvent(details);

      var sawEvent = false;
      final sub = source.messages.listen((_) => sawEvent = true);
      hub.deliver(data);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await sub.cancel();

      expect(sawEvent, isFalse);
    });

    test('invalid enum value is rejected, not emitted', () async {
      final data = await deliverCallEvent(callEventBody(outcome: 'bogus'));

      var sawEvent = false;
      final sub = source.messages.listen((_) => sawEvent = true);
      hub.deliver(data);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await sub.cancel();

      expect(sawEvent, isFalse);
    });

    test('unparseable timestamp is rejected, not emitted', () async {
      final data = await deliverCallEvent(callEventBody(startedAt: 'not-a-date'));

      var sawEvent = false;
      final sub = source.messages.listen((_) => sawEvent = true);
      hub.deliver(data);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await sub.cancel();

      expect(sawEvent, isFalse);
    });

    test('endedAt before startedAt is rejected, not emitted', () async {
      final data = await deliverCallEvent(callEventBody(
        startedAt: '2026-09-18T12:05:00.000Z',
        endedAt: '2026-09-18T12:00:00.000Z',
      ));

      var sawEvent = false;
      final sub = source.messages.listen((_) => sawEvent = true);
      hub.deliver(data);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await sub.cancel();

      expect(sawEvent, isFalse);
    });

    test('null endedAt (call still in progress / never answered) is valid', () async {
      final body = jsonEncode(callEventBody(endedAt: null));
      final data = await deliverCallEvent(callEventBody(endedAt: null));

      final first = source.messages.first;
      hub.deliver(data);
      final event = await first;

      expect(event.kind, 'call-metadata');
      expect(event.detailsJson, body);
    });
  });

  group('reaction (spec 2026-11-07-message-reactions)', () {
    Future<Map<String, dynamic>> deliverReaction(String body) async =>
        alice.messageTo(
          'archiver',
          {...await archiverKeys.getSignedIdentityBundle()},
          body,
          groupId: 'g1',
          type: 'reaction',
        );

    test('a valid reaction is archived as text metadata (hash and size '
        'only), so it can be acked', () async {
      const body = '{"targetId":"m1","emoji":"👍"}';
      final data = await deliverReaction(body);
      final first = source.messages.first;
      hub.deliver(data);
      final event = await first;
      expect(event.kind, 'text');
      expect(event.detailsJson, isNull);
      expect(event.sizeBytes, utf8.encode(body).length);
      expect(
        event.contentHashHex,
        crypto.sha256.convert(utf8.encode(body)).toString(),
      );
    });

    test('a malformed reaction is rejected, not emitted', () async {
      final data = await deliverReaction('{"targetId":"m1","emoji":"lol"}');
      var sawEvent = false;
      final sub = source.messages.listen((_) => sawEvent = true);
      hub.deliver(data);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await sub.cancel();
      expect(sawEvent, isFalse);
    });
  });

  group('pin, poll-vote (spec 2026-11-08-chat-extras) and group-topic', () {
    Future<Map<String, dynamic>> deliverControl(String type, String body) async =>
        alice.messageTo(
          'archiver',
          {...await archiverKeys.getSignedIdentityBundle()},
          body,
          groupId: 'g1',
          type: type,
        );

    for (final (type, body) in [
      ('pin', '{"targetId":"m1","pinned":true}'),
      ('poll-vote', '{"pollId":"p1","options":[0,2]}'),
      ('group-topic', '{"topic":"Q4 audit","version":1763031330123}'),
      ('group-topic', '{"topic":"","version":2}'),
    ]) {
      test('a valid $type is archived as text metadata', () async {
        final data = await deliverControl(type, body);
        final first = source.messages.first;
        hub.deliver(data);
        final event = await first;
        expect(event.kind, 'text');
        expect(event.detailsJson, isNull);
        expect(event.sizeBytes, utf8.encode(body).length);
        expect(
          event.contentHashHex,
          crypto.sha256.convert(utf8.encode(body)).toString(),
        );
      });
    }

    test('a form_response is archived without its values (metadata hash)', () async {
      const secret = 'sk-TOP-SECRET-VALUE';
      final body = jsonEncode({
        'v': 1,
        'formId': 'f1',
        'messageId': 'm1',
        'state': 'submitted',
        'answers': {'key': secret},
        'groupId': 'g1',
        'answeredAt': 1765200000000,
      });
      final data = await deliverControl('form_response', body);
      final first = source.messages.first;
      hub.deliver(data);
      final event = await first;
      const summary = '{"formId":"f1","messageId":"m1","state":"submitted"}';
      expect(event.kind, 'text');
      expect(event.detailsJson, isNull);
      expect(event.sizeBytes, utf8.encode(summary).length);
      expect(
        event.contentHashHex,
        crypto.sha256.convert(utf8.encode(summary)).toString(),
      );
    });

    test('a malformed form_response is rejected, not emitted', () async {
      final data = await deliverControl('form_response', '{"formId":"f1"}');
      var sawEvent = false;
      final sub = source.messages.listen((_) => sawEvent = true);
      hub.deliver(data);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await sub.cancel();
      expect(sawEvent, isFalse);
    });

    for (final (type, body) in [
      ('pin', '{"targetId":"m1"}'),
      ('poll-vote', '{"pollId":"p1","options":[42]}'),
      ('group-topic', '{"topic":"x","version":0}'),
      ('group-topic', '{"topic":1,"version":5}'),
      ('group-topic', 'not json'),
    ]) {
      test('a malformed $type is rejected, not emitted', () async {
        final data = await deliverControl(type, body);
        var sawEvent = false;
        final sub = source.messages.listen((_) => sawEvent = true);
        hub.deliver(data);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await sub.cancel();
        expect(sawEvent, isFalse);
      });
    }
  });
}

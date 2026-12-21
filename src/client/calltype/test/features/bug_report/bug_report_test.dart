// "Report a bug" logic (spec 2026-12-21-call-ring-fix-and-bug-report, C3).

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart' show GZipDecoder;
import 'package:calltype/core/app_version.dart';
import 'package:calltype/core/diag/diag.dart';
import 'package:calltype/features/bug_report/bug_report.dart';
import 'package:flutter_test/flutter_test.dart';

const bot = '3f2a91c4-5566-4788-9900-aabbccddeeff';
const self = '00000000-0000-4000-8000-000000000001';

void main() {
  late DateTime now;
  late DiagLog log;
  late Map<String, dynamic> found;
  late List<String> steps;
  late List<Uint8List> sent;
  var failSend = false;

  BugReportService build() => BugReportService(
    snapshot: log.snapshot,
    findByHandle: (handle) async {
      steps.add('find $handle');
      return found;
    },
    openConversation: (id, handle) async => steps.add('open $id'),
    sendFile: (id, name, bytes) async {
      if (failSend) throw StateError('offline');
      steps.add('send $id $name');
      sent.add(bytes);
    },
    selfDeviceId: self,
    platform: 'android',
    osVersion: 'TQ3A.230805.001',
    now: () => now,
  );

  setUp(() {
    now = DateTime.utc(2026, 12, 21, 19, 30);
    log = DiagLog(writer: 'ui', store: MemoryDiagStore(), now: () => now);
    found = {'deviceId': bot, 'userHandle': 'CT-96NG-BRG4', 'isBot': true};
    steps = [];
    sent = [];
    failSend = false;
  });

  test('the support handle defaults to the dev assistant bot', () {
    expect(supportHandle, 'CT-96NG-BRG4');
  });

  test('the file is exactly what the preview shows: versions, range, the '
      'note and the log lines', () async {
    log.add('call', 'state', {'to': 'ringing', 'call': '11223344'});
    now = now.add(const Duration(seconds: 30));
    log.add('call', 'end', {'cause': 'timeout_ring'});
    final service = build();
    final report = await service.prepare('  Hovor spadl po 3 s.  ');

    expect(report.name, 'jay-report-20261221T193030Z.json.gz');
    expect(report.note, 'Hovor spadl po 3 s.');
    expect(report.events, 2);
    expect(report.logBytes, greaterThan(0));
    expect(report.from, DateTime.utc(2026, 12, 21, 19, 30));
    expect(report.to, DateTime.utc(2026, 12, 21, 19, 30, 30));
    expect(report.appVersion, appVersion);
    expect(steps, isEmpty, reason: 'preparing sends and looks up nothing');

    final text = utf8.decode(GZipDecoder().decodeBytes(report.bytes));
    expect(text, report.json);
    final json = jsonDecode(text) as Map<String, dynamic>;
    expect(json['v'], 1);
    expect(json['app'], {'version': appVersion, 'platform': 'android'});
    expect(json['os'], 'TQ3A.230805.001');
    expect(json['text'], 'Hovor spadl po 3 s.');
    expect((json['log'] as List).map((e) => (e as Map)['e']), ['state', 'end']);
    expect(json.keys, {'v', 'created', 'app', 'os', 'range', 'text', 'log'});
  });

  test('the device model is in the file when known, and left out when '
      'not', () async {
    Map<String, dynamic> content(BugReport r) =>
        jsonDecode(r.json) as Map<String, dynamic>;
    final plain = await build().prepare('');
    expect(content(plain).containsKey('device'), isFalse);
    expect(plain.deviceModel, '');

    final phone = BugReportService(
      snapshot: log.snapshot,
      findByHandle: (_) async => found,
      openConversation: (_, _) async {},
      sendFile: (_, _, _) async {},
      selfDeviceId: self,
      platform: 'android',
      osVersion: 'TQ3A.230805.001',
      deviceModel: 'samsung_SM_G991B',
      now: () => now,
    );
    final report = await phone.prepare('');
    expect(content(report)['device'], 'samsung_SM_G991B');
    expect(report.deviceModel, 'samsung_SM_G991B');
  });

  test('an empty log and an empty note still make a report; a long note is '
      'cut', () async {
    final service = build();
    final empty = await service.prepare('');
    expect(empty.events, 0);
    expect(empty.from, isNull);
    final long = await service.prepare('x' * 5000);
    expect(long.note.length, bugReportNoteMax);
  });

  // Review 2 of 1.9.0: Preview, Share and Send each built a new file, so
  // events logged after the preview were sent unseen.
  test('what was previewed is what is sent: the log is frozen until the '
      'report was sent, whatever happens to the note', () async {
    final service = build();
    log.add('call', 'state', {'to': 'ringing'});
    await log.flush();
    final previewed = await service.prepare('note');
    final seen = previewed.events;
    expect(seen, greaterThan(0));
    // The app goes on logging while the user reads the preview.
    now = now.add(const Duration(seconds: 20));
    log.add('call', 'state', {'to': 'ringing'});
    await log.flush();

    final shared = await service.prepare('note');
    final same = await service.prepare(' note ');
    expect(identical(shared, previewed), isTrue);
    expect(same.bytes, previewed.bytes);

    // Review 3: the note is edited after the preview. The file is new,
    // the log in it is the one the screen showed.
    final edited = await service.prepare('another note');
    expect(edited.note, 'another note');
    expect(edited.events, seen);
    expect(edited.logBytes, previewed.logBytes);
    expect(edited.to, previewed.to);
    expect(edited.name, previewed.name);
    final content = jsonDecode(edited.json) as Map<String, dynamic>;
    expect(content['text'], 'another note');
    expect(content['log'], (jsonDecode(previewed.json) as Map)['log']);
    expect(content['created'], (jsonDecode(previewed.json) as Map)['created']);
    expect(await service.send(edited), BugReportResult.queued);
    expect(sent.single, edited.bytes);

    // Another visit of the screen (its own service) and the next report
    // after a send are fresh.
    expect((await build().prepare('note')).events, seen + 1);
    now = now.add(BugReportService.minInterval);
    final next = await service.prepare('another note');
    expect(next.events, greaterThan(seen));
    expect(next.name, isNot(previewed.name));
  });

  test('send resolves the handle, opens the chat and sends the file', () async {
    final service = build();
    final report = await service.prepare('note');
    expect(await service.send(report), BugReportResult.queued);
    expect(steps, [
      'find CT-96NG-BRG4',
      'open $bot',
      'send $bot ${report.name}',
    ]);
    expect(sent.single, report.bytes);
  });

  test('fails closed when the handle is not the support bot', () async {
    final service = build();
    final report = await service.prepare('note');
    for (final wrong in <Map<String, dynamic>>[
      {'deviceId': bot, 'userHandle': 'CT-96NG-BRG4', 'isBot': false},
      {'deviceId': bot, 'userHandle': 'CT-AAAA-BBBB', 'isBot': true},
      {'deviceId': self, 'userHandle': 'CT-96NG-BRG4', 'isBot': true},
      {'userHandle': 'CT-96NG-BRG4', 'isBot': true},
    ]) {
      found = wrong;
      expect(
        await service.send(report),
        BugReportResult.supportUnavailable,
        reason: '$wrong',
      );
    }
    expect(sent, isEmpty);
    expect(steps.where((s) => s.startsWith('open')), isEmpty);
  });

  test('a lookup error is "unavailable", a send error is "failed"; neither '
      'starts the one-minute limit', () async {
    final failingLookup = BugReportService(
      snapshot: log.snapshot,
      findByHandle: (_) => throw StateError('offline'),
      openConversation: (_, _) async {},
      sendFile: (_, _, _) async {},
      selfDeviceId: self,
      platform: 'web',
      osVersion: 'web',
    );
    final report = await failingLookup.prepare('');
    expect(
      await failingLookup.send(report),
      BugReportResult.supportUnavailable,
    );

    final service = build();
    failSend = true;
    expect(await service.send(report), BugReportResult.failed);
    failSend = false;
    expect(await service.send(report), BugReportResult.queued);
  });

  test('one report a minute', () async {
    final service = build();
    final report = await service.prepare('');
    expect(await service.send(report), BugReportResult.queued);
    now = now.add(const Duration(seconds: 59));
    expect(await service.send(report), BugReportResult.tooSoon);
    now = now.add(const Duration(seconds: 2));
    expect(await service.send(report), BugReportResult.queued);
    expect(sent, hasLength(2));
  });
}

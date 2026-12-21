// Device diagnostic log (spec 2026-12-21-call-ring-fix-and-bug-report, C2):
// nothing personal can be written, 15 minutes are kept, the disk use is
// bounded, the log survives a restart and two isolates can write.

import 'dart:convert';
import 'dart:io';

import 'package:calltype/core/diag/diag.dart';
import 'package:calltype/core/diag/diag_store_io.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

const deviceId = '3f2a91c4-5566-4788-9900-aabbccddeeff';
const sdp = 'v=0\r\no=- 46117317 2 IN IP4 192.168.1.20\r\nm=audio 9 UDP/TLS';
const candidate =
    'candidate:842163049 1 udp 1677729535 203.0.113.7 46154 typ srflx';
const token =
    'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N';

void main() {
  late DateTime now;
  late MemoryDiagStore store;
  late DiagLog log;

  setUp(() {
    now = DateTime.utc(2026, 12, 21, 19);
    store = MemoryDiagStore();
    log = DiagLog(writer: 'ui', store: store, now: () => now);
  });

  test('values are codes: text, SDP, addresses, tokens, names and full ids '
      'never reach the store', () async {
    log.add('call', 'signal_in', {
      'ok': true,
      'ms': const Duration(seconds: 60),
      'type': 'offer',
      'from': deviceId,
      'handle': 'CT-96NG-BRG4',
      'text': 'Ahoj Martine, heslo je 1234',
      'sdp': sdp,
      'ice': candidate,
      'ip4': '203.0.113.7',
      'ip6': 'fd12:3456:789a:1::2',
      'ip6b': '2a00:1450:4001:80b::200a',
      'token': token,
      'name': 'Martin Zahalka',
      'file': 'smlouva 2026.pdf',
      'email': 'martin@example.cz',
      'key': 'q83vEjRWeJCrze8SNFZ4kKvN7xI0VniQq83vEjRWeJA',
      'list': ['a', 'b'],
    });
    log.addError(
      'decode_failed',
      FormatException('Unexpected character', 'Ahoj Martine, heslo je 1234'),
      StackTrace.current,
    );
    log.addError('hub', StateError('not_own_device'));
    await log.flush();

    final written = store.lines.join('\n');
    for (final secret in [
      deviceId,
      'CT-96NG-BRG4',
      'BRG4',
      'Ahoj',
      'heslo',
      '192.168',
      '203.0.113',
      'fd12',
      '2a00',
      'eyJ',
      'Martin',
      'smlouva',
      'example.cz',
      'q83vEjRW',
      'UDP/TLS',
      'srflx',
    ]) {
      expect(written, isNot(contains(secret)), reason: secret);
    }
    final first = jsonDecode(store.lines.first) as Map;
    expect(first['d'], containsPair('type', 'offer'));
    expect(first['d'], containsPair('from', '3f2a'));
    expect(first['d'], containsPair('handle', '96ng'));
    expect(first['d'], containsPair('ok', true));
    expect(first['d'], containsPair('ms', 60000));
    expect(first['d'], containsPair('text', 'invalid'));
    final error = jsonDecode(store.lines[1]) as Map;
    expect(error['d'], {'type': 'FormatException'});
    expect(error['st'], isNotEmpty, reason: 'errors keep their stack');
    // Only package and SDK locations: a `file:` frame holds a local path
    // (the home folder name), so it is left out.
    expect(written, isNot(contains('file:')));
    expect(written, isNot(contains(Directory.current.path)));
    expect((jsonDecode(store.lines[2]) as Map)['d'], {
      'type': 'StateError',
      'msg': 'not_own_device',
    });
    // Every line passes the check a report applies again.
    for (final line in store.lines) {
      expect(diagLineTime(line), isNotNull, reason: line);
    }
  });

  test('ids are cut: 4 characters of a device id, 8 of a call id', () {
    expect(Diag.id(deviceId), '3f2a');
    expect(Diag.id('CT-96NG-BRG4'), '96ng');
    expect(Diag.call(deviceId), '3f2a91c4');
    expect(Diag.id(null), isNull);
    // Review 2 of 1.9.0: ids come from peers and pushes, and the server
    // relays any text of up to 64 characters as a call id. Only a whole
    // UUID (or handle) is shortened; the start of anything else (a name,
    // a file name) never reaches the log.
    for (final foreign in [
      'Martin Zahalka',
      'martin',
      'holiday.jpg',
      'abcd',
      '3f2a91c4',
      '3f2a91c4-0000',
      '$deviceId ',
      'x$deviceId',
    ]) {
      expect(Diag.call(foreign), 'invalid', reason: foreign);
      expect(Diag.id(foreign), 'invalid', reason: foreign);
    }
    expect(Diag.call(deviceId.toUpperCase()), '3f2a91c4');
    expect(Diag.call(''), isNull);
  });

  test('a snapshot holds the last 15 minutes only, oldest first, and drops '
      'damaged or foreign lines', () async {
    log.add('hub', 'connect_ok', {});
    now = now.add(const Duration(seconds: 2));
    log.add('call', 'state', {'to': 'ringing'});
    await log.flush();
    store.lines
      ..add(
        '{"t":"2026-12-21T19:00:01.000Z","i":"ui","n":9,"c":"x","e":"y",'
        '"d":{"text":"Ahoj Martine"}}',
      )
      ..add('{"t":"2026-12-21T19:00:01.000Z","i":"ui","n":9,"c":"x"')
      ..add(
        '{"t":"2026-12-21T19:00:01.000Z","i":"ui","n":9,"c":"x","e":"y",'
        '"extra":"field"}',
      );

    now = DateTime.utc(2026, 12, 21, 19, 14, 59);
    expect((await log.snapshot()).lines, hasLength(2), reason: '899 s');
    final snapshot = await log.snapshot();
    expect(snapshot.from, DateTime.utc(2026, 12, 21, 19));
    expect(snapshot.lines.first, contains('connect_ok'));
    expect(snapshot.bytes, greaterThan(0));

    now = DateTime.utc(2026, 12, 21, 19, 15, 1);
    expect((await log.snapshot()).lines, hasLength(1), reason: '901 s');
    now = DateTime.utc(2026, 12, 21, 19, 15, 3);
    expect((await log.snapshot()).lines, isEmpty);
    // The clock was set back: lines "from the future" are not in a window
    // that ends now.
    now = DateTime.utc(2026, 12, 21, 18);
    expect((await log.snapshot()).lines, isEmpty);
  });

  // Review 1 of 1.9.0: a code-shaped check is not enough for text that
  // comes from the other side of a call or from an exception.
  test('words from a peer or an exception are written only when they are '
      'known ones', () async {
    expect(Diag.oneOf('declined', diagHangupReasons), 'declined');
    expect(Diag.oneOf('Alice', diagHangupReasons), 'other');
    expect(Diag.oneOf('invoice.pdf', diagHangupReasons), 'other');
    expect(Diag.oneOf(null, diagSignalTypes), 'other');
    expect(Diag.oneOf('offer', diagSignalTypes), 'offer');

    log.addError('call_signal_failed', StateError('Alice'));
    log.addError('call_signal_failed', Exception('invoice.pdf'));
    log.addError('call_signal_failed', StateError('abc123'));
    log.addError('hub', Exception('HubException: not_own_device'));
    await log.flush();
    final written = store.lines.join('\n');
    for (final leak in ['Alice', 'invoice', 'abc123']) {
      expect(written, isNot(contains(leak)));
    }
    final data = [
      for (final l in store.lines) (jsonDecode(l) as Map)['d'] as Map,
    ];
    expect(data.map((d) => d['msg']), [null, null, null, 'not_own_device']);
    expect(data.first['type'], 'StateError');
  });

  test('a stored line with an unknown hangup reason or error text is not '
      'part of a report (a line of an older build)', () async {
    String line(Map<String, Object?> d, [String c = 'call']) => jsonEncode({
      't': now.toIso8601String(),
      'i': 'ui',
      'n': 1,
      'c': c,
      'e': 'signal_in',
      'd': d,
    });
    store.lines.addAll([
      line({'type': 'hangup', 'reason': 'Alice'}),
      line({'type': 'hangup', 'reason': 'declined'}),
      line({'type': 'hangup', 'reason': 'other'}),
      line({'type': 'StateError', 'msg': 'invoice.pdf'}, 'err'),
      line({'type': 'StateError', 'msg': 'not_own_device'}, 'err'),
    ]);
    final kept = (await log.snapshot()).lines.join('\n');
    expect(kept, isNot(contains('Alice')));
    expect(kept, isNot(contains('invoice')));
    expect(kept, contains('declined'));
    expect(kept, contains('not_own_device'));
    expect((await log.snapshot()).lines, hasLength(3));
  });

  test('a quiet session: stored lines go after 15 minutes without any '
      'further write, and the timer stops', () {
    fakeAsync((async) {
      var clock = DateTime.utc(2026, 12, 21, 19);
      final memory = MemoryDiagStore();
      final quiet = DiagLog(
        writer: 'ui',
        store: memory,
        now: () => clock.add(async.elapsed),
      );
      quiet.add('call', 'state', {'to': 'ringing'});
      async.elapse(const Duration(minutes: 14));
      expect(memory.lines, hasLength(1));
      async.elapse(const Duration(minutes: 2));
      expect(memory.lines, isEmpty, reason: 'nothing was written meanwhile');
      expect(async.pendingTimers, isEmpty, reason: 'an idle log has no timer');
    });
  });

  test('a store that fails loses lines, never the caller', () async {
    final failing = DiagLog(writer: 'ui', store: _Failing(), now: () => now);
    failing.add('call', 'state', {});
    await failing.flush();
    expect((await failing.snapshot()).lines, isEmpty);
  });

  group('files', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('diag'));
    tearDown(() => dir.deleteSync(recursive: true));

    DiagLog open(String writer, FileDiagStore store) =>
        DiagLog(writer: writer, store: store, now: () => now);

    test(
      'the log survives a restart and two writers do not share a file',
      () async {
        final first = open('ui', FileDiagStore(() async => dir));
        first.add('call', 'state', {'to': 'ringing'});
        await first.flush();
        // The background isolate: its own store object, its own files.
        now = now.add(const Duration(seconds: 1));
        final background = open('bg', FileDiagStore(() async => dir));
        background.add('push', 'bg_other', {});
        await background.flush();
        // A new app run.
        now = now.add(const Duration(seconds: 5));
        final second = open('ui', FileDiagStore(() async => dir));
        second.add('app', 'start', {});
        final lines = (await second.snapshot()).lines;
        expect(lines, hasLength(3));
        expect(lines.map((l) => (jsonDecode(l) as Map)['e']), [
          'state',
          'bg_other',
          'start',
        ]);
        expect(
          dir.listSync().map((f) => f.uri.pathSegments.last),
          hasLength(3),
        );
      },
    );

    // Review 1 of 1.9.0: sparse writes kept one small segment "fresh" and
    // hours of lines with it.
    test('sparse writes over two hours: nothing older than 15 minutes '
        'stays on disk', () async {
      final store = FileDiagStore(() async => dir);
      final writer = open('ui', store);
      final start = now;
      for (var minute = 0; minute <= 120; minute += 2) {
        now = start.add(Duration(minutes: minute));
        writer.add('hub', 'retry_planned', {'attempt': minute});
        await writer.flush();
        await store.prune(now);
      }
      final oldest = now.subtract(diagRetention);
      final times = [
        for (final file in dir.listSync().whereType<File>())
          for (final line in file.readAsLinesSync())
            DateTime.parse((jsonDecode(line) as Map)['t'] as String),
      ];
      expect(times, isNotEmpty);
      expect(times.where((t) => t.isBefore(oldest)), isEmpty);
      expect(times.length, inInclusiveRange(7, 8));

      // Nothing is written any more: the next pass empties the directory.
      now = now.add(const Duration(minutes: 16));
      expect(await store.prune(now), isFalse);
      expect(dir.listSync(), isEmpty);
      // And the writer starts a new segment afterwards.
      writer.add('app', 'start', {});
      await writer.flush();
      expect((await writer.snapshot()).lines, hasLength(1));
    });

    test('a segment is closed after 30 s, whatever its size', () async {
      final store = FileDiagStore(() async => dir);
      final writer = open('ui', store);
      for (var i = 0; i < 4; i++) {
        writer.add('hub', 'closed', {});
        await writer.flush();
        now = now.add(const Duration(seconds: 20));
      }
      expect(dir.listSync(), hasLength(2));
    });

    test(
      'disk use stays inside the writer budget and old segments go',
      () async {
        final store = FileDiagStore(
          () async => dir,
          segmentBytes: 2000,
          budgets: const {'ui': 8000},
        );
        final writer = open('ui', store);
        for (var i = 0; i < 400; i++) {
          writer.add('hub', 'retry_planned', {'attempt': i, 'ms': 1000});
          if (i % 10 == 0) await writer.flush();
          now = now.add(const Duration(milliseconds: 100));
        }
        await writer.flush();
        int size() => dir.listSync().whereType<File>().fold(
          0,
          (sum, f) => sum + f.lengthSync(),
        );
        expect(size(), lessThanOrEqualTo(8000));
        expect((await writer.snapshot()).lines, isNotEmpty);

        // 16 minutes later the next write starts a segment and the stale
        // ones (every line in them is too old) are deleted.
        now = now.add(const Duration(minutes: 16));
        final next = open(
          'ui',
          FileDiagStore(() async => dir, segmentBytes: 2000),
        );
        next.add('app', 'start', {});
        await next.flush();
        expect(dir.listSync(), hasLength(1));
      },
    );
  });

  // Review 3 of 1.9.0: application support is part of the device's
  // automatic backups; the log must stay on the device.
  test(
    'the log lives in the cache directory, which no backup copies',
    () async {
      final directory = await diagDirectory(
        cache: () async => Directory('${Directory.systemTemp.path}/jay-cache'),
      );
      expect(
        directory.path,
        '${Directory.systemTemp.path}/jay-cache${Platform.pathSeparator}diag',
      );
    },
  );
}

class _Failing implements DiagStore {
  @override
  Future<bool> prune(DateTime now) async => false;
  @override
  Future<void> append(String writer, List<String> lines, DateTime now) =>
      throw const FileSystemException('disk full');
  @override
  Future<List<String>> read() => throw const FileSystemException('gone');
  @override
  Future<void> clear() async {}
}

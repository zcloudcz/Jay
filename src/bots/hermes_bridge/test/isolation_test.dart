// Key isolation of hermes_bridge (spec 2026-12-09-spaces/arch-key-isolation
// 2.0, 2.2, section 5 "Hermes", AC-D10, AC-D13). Unit tests use a fake
// `/proc/net` folder; the Linux group starts real listeners (a fake Hermes
// in this process, the real bridge binary, and where available a listener
// of ANOTHER OS user) in throwaway folders. Nothing here touches the
// running hermes-gateway or jay-bridge services.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:hermes_bridge/hermes_bridge.dart';
import 'package:test/test.dart';

/// `/proc/net/tcp` header plus one LISTEN line per entry (little endian,
/// like the kernel prints on x86 and arm64).
String procTcp(List<(String hexAddr, int port, int uid)> rows) {
  final b = StringBuffer(
    '  sl  local_address rem_address   st tx_queue rx_queue tr tm->when '
    'retrnsmt   uid  timeout inode\n',
  );
  var i = 0;
  for (final (addr, port, uid) in rows) {
    final p = port.toRadixString(16).toUpperCase().padLeft(4, '0');
    b.writeln(
      '   ${i++}: $addr:$p 00000000:0000 0A 00000000:00000000 00:00000000 '
      '00000000  $uid        0 12345 1 0000000000000000 100 0 0 10 0',
    );
  }
  return b.toString();
}

const lo = '0100007F'; // 127.0.0.1
const any4 = '00000000'; // 0.0.0.0
const lan = '6F01A8C0'; // 192.168.1.111

void main() {
  late Directory tmp;
  late String store;
  late BotLayout layout;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('hermes-iso-');
    final state = Directory('${tmp.path}/bot/state')
      ..createSync(recursive: true);
    if (!Platform.isWindows) Process.runSync('chmod', ['700', state.path]);
    store = '${state.path}/bot.store';
    layout = BotLayout(storePath: store);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// A fake `/proc` whose `net/tcp` lists [rows].
  String fakeProc(List<(String, int, int)> rows) {
    final net = Directory('${tmp.path}/proc/net')..createSync(recursive: true);
    File('${net.path}/tcp').writeAsStringSync(procTcp(rows));
    return '${tmp.path}/proc';
  }

  Map<String, String> env([Map<String, String> extra = const {}]) => {
    'BOT_STORE_PATH': store,
    'HERMES_URL': 'http://127.0.0.1:8642',
    ...extra,
  };

  void oldStore({bool marker = false}) {
    File(store).writeAsStringSync('old');
    if (marker) writeIsolationMarker(store);
  }

  group('parsing', () {
    test('/proc/net/tcp LISTEN lines, IPv4 and IPv6', () {
      final v4 = parseProcNetTcp(
        procTcp([(lo, 8642, 1000), (any4, 22, 0)]),
        v6: false,
      );
      expect(v4.map((l) => (l.address, l.port, l.uid)), [
        ('127.0.0.1', 8642, 1000),
        ('0.0.0.0', 22, 0),
      ]);
      final v6 = parseProcNetTcp(
        procTcp([
          ('00000000000000000000000001000000', 8642, 4242), // ::1
          ('0000000000000000FFFF00000100007F', 8642, 7), // ::ffff:127.0.0.1
        ]),
        v6: true,
      );
      expect(v6.map((l) => l.address), ['::1', '::ffff:127.0.0.1']);
      // Not LISTEN (01 = established) is ignored.
      expect(
        parseProcNetTcp(
          procTcp([(lo, 1, 1)]).replaceFirst(' 0A ', ' 01 '),
          v6: false,
        ),
        isEmpty,
      );
    });

    test('listener matching: exact, wildcard, mapped, localhost', () {
      const ls = [
        ProcListener('127.0.0.53', 53, 990),
        ProcListener('127.0.0.54', 53, 991),
        ProcListener('0.0.0.0', 80, 33),
        ProcListener('::ffff:127.0.0.1', 8642, 5),
        ProcListener('192.168.1.5', 8642, 6),
      ];
      expect(listenerUids(ls, 53, ['127.0.0.53']), {990});
      expect(listenerUids(ls, 80, ['127.0.0.1']), {33});
      expect(listenerUids(ls, 8642, ['127.0.0.1']), {5});
      expect(listenerUids(ls, 8642, const []), {5});
      expect(listenerUids(ls, 9, ['127.0.0.1']), isEmpty);
    });

    test('loopback hosts and own addresses count as local', () async {
      for (final h in [
        'localhost',
        '127.0.0.1',
        '127.1.2.3',
        '::1',
        '0.0.0.0',
      ]) {
        expect(isLoopbackHost(h), isTrue, reason: h);
      }
      expect(isLoopbackHost('hermes'), isFalse);
      Future<List<InternetAddress>> own() async => [
        InternetAddress('192.168.1.111'),
      ];
      final lanIp = await hermesPlacement('192.168.1.111', localAddresses: own);
      expect(lanIp.placement, HermesPlacement.local);
      final other = await hermesPlacement(
        'hermes',
        resolve: (_) async => [InternetAddress('172.20.0.3')],
        localAddresses: own,
      );
      expect(other.placement, HermesPlacement.remote);
      final none = await hermesPlacement(
        'nowhere.invalid',
        resolve: (_) async => throw const SocketException('no'),
        localAddresses: own,
      );
      expect(none.placement, HermesPlacement.remote);
    });
  });

  group('mode decision (fake /proc)', () {
    Future<HermesIsolation> prepare(
      List<(String, int, int)> rows, {
      Map<String, String> extra = const {},
      int uid = 1000,
    }) => prepareHermesIsolation(
      env(extra),
      layout: layout,
      os: 'linux',
      ownUid: uid,
      procRoot: fakeProc(rows),
      wait: Duration.zero,
    );

    test(
      'AC-D10: same-user Hermes on a NEW store is refused (exit 78)',
      () async {
        await expectLater(
          prepare([(lo, 8642, 1000)]),
          throwsA(
            isA<HermesIsolationRefused>().having(
              (e) => e.message,
              'message',
              allOf(contains('same OS user'), contains('--bridge-user')),
            ),
          ),
        );
        expect(isolationExitCode, 78);
      },
    );

    test('same-user Hermes on an OLD store runs unisolated, '
        'secrets and tools off', () async {
      oldStore();
      final iso = await prepare(
        [(lo, 8642, 1000)],
        extra: {'AGENT_TOOLS': 'on'},
      );
      expect(iso.decision.status, 'unisolated');
      expect(iso.decision.backend, hermesBackendSameUser);
      expect(iso.allowsSecrets, isFalse);
      expect(iso.decision.allowsAgentTools, isFalse);
      expect(iso.decision.allowsGrant('secrets', rootOwner: false), isFalse);
      expect(iso.warnings.join('\n'), contains('UNISOLATED'));
      expect(iso.warnings.join('\n'), contains('AGENT_TOOLS stays off'));
      expect(iso.decision.toStatus().mode, BotIsolationMode.unisolated);
      expect(iso.decision.checkedAt, isNotNull);
    });

    test(
      'an old store with the marker or ISOLATION=required fails closed',
      () async {
        oldStore(marker: true);
        await expectLater(
          prepare([(lo, 8642, 1000)]),
          throwsA(isA<HermesIsolationRefused>()),
        );
        File(isolationMarkerPath(store)).deleteSync();
        await expectLater(
          prepare([(lo, 8642, 1000)], extra: {'ISOLATION': 'required'}),
          throwsA(isA<HermesIsolationRefused>()),
        );
      },
    );

    test('operator ISOLATION=unisolated starts a new store, visibly', () async {
      final iso = await prepare(
        [(lo, 8642, 1000)],
        extra: {'ISOLATION': 'unisolated'},
      );
      expect(iso.decision.status, 'unisolated');
      expect(iso.allowsSecrets, isFalse);
    });

    test(
      'AC-D10: Hermes as another user (bridge-user) is verified',
      () async {
        final iso = await prepare([(lo, 8642, 4242)]);
        expect(iso.decision.status, 'verified');
        expect(iso.decision.backend, hermesBackendBridgeUser);
        expect(iso.allowsSecrets, isTrue);
        expect(iso.decision.allowsAgentTools, isTrue);
        final s = iso.decision.toStatus();
        expect(s.mode, BotIsolationMode.verified);
        expect(s.backend, 'bridge-user');
        expect(s.checkedAt, isNotNull);
      },
      testOn: '!windows',
    );

    test(
      'another user, but the state folder is group-readable: refused',
      () async {
        Process.runSync('chmod', ['750', layout.stateDir]);
        await expectLater(
          prepare([(lo, 8642, 4242)]),
          throwsA(
            isA<HermesIsolationRefused>().having(
              (e) => e.message,
              'message',
              contains(layout.stateDir),
            ),
          ),
        );
      },
      testOn: '!windows',
    );

    test('root, nobody listening, or a same-user socket among others: '
        'treated as shared', () async {
      await expectLater(
        prepare([(lo, 8642, 0)]),
        throwsA(isA<HermesIsolationRefused>()),
      );
      await expectLater(
        prepare(const []),
        throwsA(isA<HermesIsolationRefused>()),
      );
      await expectLater(
        prepare([(lo, 8642, 4242), (any4, 8642, 1000)]),
        throwsA(isA<HermesIsolationRefused>()),
      );
    });

    test('AC-D10: a remote Hermes reports not_applicable', () async {
      final iso = await prepareHermesIsolation(
        env({'HERMES_URL': 'http://hermes:8642'}),
        layout: layout,
        os: 'linux',
        ownUid: 1000,
        procRoot: fakeProc([(lo, 8642, 1000)]),
        wait: Duration.zero,
        resolve: (_) async => [InternetAddress('172.20.0.3')],
        localAddresses: () async => [InternetAddress('172.20.0.2')],
      );
      expect(iso.decision.status, 'not_applicable');
      expect(iso.decision.backend, hermesBackendRemote);
      expect(iso.allowsSecrets, isTrue);
      expect(iso.decision.toStatus().mode, BotIsolationMode.notApplicable);
    });

    test('own LAN address is the same Hermes, not remote', () async {
      await expectLater(
        prepareHermesIsolation(
          env({'HERMES_URL': 'http://192.168.1.111:8642'}),
          layout: layout,
          os: 'linux',
          ownUid: 1000,
          procRoot: fakeProc([(lan, 8642, 1000)]),
          wait: Duration.zero,
          localAddresses: () async => [InternetAddress('192.168.1.111')],
        ),
        throwsA(isA<HermesIsolationRefused>()),
      );
    });

    test('macOS: own lsof listener = shared; a foreign one is not verified '
        'yet (new store refused, old store unisolated)', () async {
      Future<HermesIsolation> mac({
        required String lsof,
        required bool answers,
      }) => prepareHermesIsolation(
        env(),
        layout: layout,
        os: 'macos',
        ownUid: 501,
        wait: Duration.zero,
        runLsof: (_) async => ProcessResult(1, 0, lsof, ''),
        connect: (_, _) async => answers,
      );
      await expectLater(
        mac(lsof: 'p123\nu501\n', answers: true),
        throwsA(
          isA<HermesIsolationRefused>().having(
            (e) => e.message,
            'm',
            contains('same OS user'),
          ),
        ),
      );
      await expectLater(
        mac(lsof: '', answers: true),
        throwsA(
          isA<HermesIsolationRefused>().having(
            (e) => e.message,
            'm',
            contains('not verified'),
          ),
        ),
      );
      oldStore();
      final iso = await mac(lsof: '', answers: true);
      expect(iso.decision.status, 'unisolated');
      expect(hermesMacosBridgeUserVerified, isFalse);
    }, testOn: '!windows');

    test('Windows: the owner cannot be determined, so it is shared', () async {
      await expectLater(
        prepareHermesIsolation(
          env(),
          layout: layout,
          os: 'windows',
          ownUid: 1000,
          wait: Duration.zero,
        ),
        throwsA(isA<HermesIsolationRefused>()),
      );
    });
  });

  group('forms while unisolated', () {
    test('no secret fields and no secrets file', () async {
      final forms = HermesForms(secrets: null);
      expect(forms.allowsSecrets, isFalse);
      final form = FormRequest(
        id: 'f',
        title: 'Login',
        expiresAt: DateTime.now().add(const Duration(minutes: 5)),
        fields: const [
          BotFormField(id: 'pw', label: 'Password', type: FormFieldType.secret),
        ],
      );
      final text = await forms.describe(
        BotFormResponse.internal(
          formId: 'f',
          messageId: 'm1',
          state: BotFormState.submitted,
          answers: const {'pw': 'hunter2-value'},
          senderId: 's',
          conversationId: 'c',
          groupId: null,
          sensitive: true,
          form: form,
        ),
        (_) {},
      );
      expect(text, contains('not saved'));
      expect(text, isNot(contains('hunter2-value')));
    });
  });

  group('real listeners (Linux)', () {
    test('a fake Hermes of THIS user on a new store is refused', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      await expectLater(
        prepareHermesIsolation(
          env({'HERMES_URL': 'http://127.0.0.1:${server.port}'}),
          layout: layout,
          wait: Duration.zero,
        ),
        throwsA(
          isA<HermesIsolationRefused>().having(
            (e) => e.message,
            'm',
            contains('same OS user'),
          ),
        ),
      );
    });

    test('a listener of ANOTHER system user (systemd-resolved) is '
        'recognised as separate', () async {
      final tcp = File('/proc/net/tcp').readAsStringSync();
      final resolved = parseProcNetTcp(
        tcp,
        v6: false,
      ).where((l) => l.address == '127.0.0.53' && l.port == 53 && l.uid != 0);
      if (resolved.isEmpty) {
        markTestSkipped('no systemd-resolved TCP listener on 127.0.0.53:53');
        return;
      }
      final iso = await prepareHermesIsolation(
        env({'HERMES_URL': 'http://127.0.0.53:53'}),
        layout: layout,
        wait: Duration.zero,
      );
      expect(iso.decision.status, 'verified');
      expect(iso.listener.uid, resolved.first.uid);
    });

    test('a fake Hermes run as user nobody cannot read state/ and the '
        'bridge reports verified', () async {
      final sudo = Process.runSync('sudo', ['-n', '-u', 'nobody', 'true']);
      if (sudo.exitCode != 0) {
        markTestSkipped('no passwordless sudo -u nobody here');
        return;
      }
      final keyFile = File('${layout.stateDir}/bot.key')
        ..writeAsStringSync('not-a-real-key\n');
      // As the installer writes it (the test runner's umask is 022).
      Process.runSync('chmod', ['600', keyFile.path]);
      final port = await _freePort();
      // A listener owned by nobody for 20 s, then it exits by itself.
      final hermes = await Process.start('sudo', [
        '-n',
        '-u',
        'nobody',
        'python3',
        '-c',
        'import socket,time\n'
            's=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)\n'
            's.bind(("127.0.0.1",$port)); s.listen(); print("up", flush=True); time.sleep(20)',
      ]);
      addTearDown(
        () => Process.runSync('sudo', [
          '-n',
          '-u',
          'nobody',
          'pkill',
          '-u',
          'nobody',
          '-f',
          'socket.SO_REUSEADDR',
        ]),
      );
      await hermes.stdout
          .transform(utf8.decoder)
          .firstWhere((l) => l.contains('up'));
      final iso = await prepareHermesIsolation(
        env({'HERMES_URL': 'http://127.0.0.1:$port'}),
        layout: layout,
        wait: const Duration(seconds: 5),
      );
      expect(iso.decision.status, 'verified');
      expect(iso.decision.backend, 'bridge-user');
      // The boundary itself: Hermes' user cannot read the key file, the
      // bridge's user can (proves the check is able to fail).
      final asHermes = Process.runSync('sudo', [
        '-n',
        '-u',
        'nobody',
        'cat',
        '${layout.stateDir}/bot.key',
      ]);
      expect(asHermes.exitCode, isNot(0));
      expect(File('${layout.stateDir}/bot.key').readAsStringSync(), isNotEmpty);
    });
  }, testOn: 'linux');

  group('bridge binary (Linux, real process)', () {
    late ServerSocket hermes;
    setUp(() async {
      hermes = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    });
    tearDown(() => hermes.close());

    Future<ProcessResult> runBridge(Map<String, String> extra) => Process.run(
      Platform.resolvedExecutable,
      // `dart <file>`, not `dart run`: `dart run` reruns the build hooks,
      // which rewrite .dart_tool/lib/libsqlite3.so while test files running
      // in parallel have it mapped (they crash with SIGBUS).
      ['bin/hermes_bridge.dart'],
      environment: {
        'PATH': Platform.environment['PATH'] ?? '/usr/bin:/bin',
        'HOME': tmp.path,
        'CALLTYPE_API_URL': 'http://127.0.0.1:9',
        'BOT_STORE_PATH': store,
        'BOT_STORE_KEY': base64Encode(List.filled(32, 7)),
        'HERMES_API_KEY': 'hermes-test-key-1234',
        'HERMES_URL': 'http://127.0.0.1:${hermes.port}',
        'HERMES_DETECT_SECONDS': '0',
        'MEDIA_MODE': 'off',
        ...extra,
      },
      includeParentEnvironment: false,
    ).timeout(const Duration(minutes: 3));

    test('AC-D10: new store next to a same-user Hermes exits 78 and '
        'creates no store', () async {
      final r = await runBridge(const {});
      expect(r.exitCode, 78, reason: '${r.stdout}\n${r.stderr}');
      expect('${r.stderr}', contains('--bridge-user'));
      expect(File(store).existsSync(), isFalse);
      expect('${r.stdout}${r.stderr}', isNot(contains('hermes-test-key-1234')));
    });

    test('old store next to a same-user Hermes starts unisolated', () async {
      final key = EncryptedFileStore.parseKey(base64Encode(List.filled(32, 7)));
      final s = await EncryptedFileStore.open(store, key);
      await s.write('probe', 'old runtime');
      expect(File(store).existsSync(), isTrue);
      final r = await runBridge(const {});
      // It got past isolation and failed only on the unreachable Jay API.
      expect(r.exitCode, 69, reason: '${r.stdout}\n${r.stderr}');
      expect('${r.stdout}', contains('UNISOLATED'));
      expect('${r.stdout}', contains('Isolation: unisolated'));
      expect(File(isolationMarkerPath(store)).existsSync(), isFalse);
    });

    test('remote Hermes reports not_applicable', () async {
      final r = await runBridge({'HERMES_URL': 'http://192.0.2.10:8642'});
      expect(r.exitCode, 69, reason: '${r.stdout}\n${r.stderr}');
      expect('${r.stdout}', contains('Isolation: not_applicable'));
    });
  }, testOn: 'linux');
}

Future<int> _freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final p = s.port;
  await s.close();
  return p;
}

// hermes_bridge AGENT_TOOLS (arch-agent-api.md 2.1): `POST /rpc` on the
// loopback endpoint takes RUN tokens only and answers exactly like the
// daemon socket; the `jay` CLI reaches it with JAY_AGENT_URL; the gate keeps
// tools off when unisolated or on a refused platform.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:hermes_bridge/hermes_bridge.dart';
import 'package:jay_agent/jay_agent.dart'
    show AgentConfig, AllowList, ButtonConfirmer, runJayCli;
import 'package:test/test.dart';

import '../../jay_agent/test/support.dart'
    show Harness, aliceId, groupG1, groupG3;

class _Capture {
  _Capture() {
    _listened = _c.stream.forEach(_b.add);
  }
  final _c = StreamController<List<int>>();
  final _b = BytesBuilder();
  late final Future<void> _listened;
  late final IOSink sink = IOSink(_c);

  Future<String> done() async {
    await sink.close();
    await _listened;
    return utf8.decode(_b.toBytes());
  }
}

IsolationDecision _decision({required bool isolated}) => decideIsolation(
  hasModelProcess: true,
  newStore: isolated,
  markerPresent: false,
  setting: isolated ? null : 'unisolated',
  probe: const ProbeReport(),
  backend: 'bridge-user',
);

void main() {
  late Harness h;
  late HttpServer server;
  late HermesAgentTools tools;
  late Uri rpc;

  setUp(() async {
    h = await Harness.start(config: AgentConfig(allow: AllowList(['*'])));
    tools = HermesAgentTools(
      service: h.service,
      url: Uri.parse('http://127.0.0.1:0/rpc'),
      confirmer: ButtonConfirmer(post: (_, _, _) async => 'x'),
    );
    server = (await startSendEndpoint(
      key: null,
      send: (_, _) async => SendOutcome.sent,
      rpc: tools.handleRpc,
      log: (_) {},
      port: 0,
    ))!;
    rpc = Uri.parse('http://127.0.0.1:${server.port}/rpc');
  });

  tearDown(() async {
    await server.close(force: true);
    await h.close();
  });

  Future<Map> post(Object body, {String method = 'POST'}) async {
    final c = HttpClient();
    try {
      final req = await c.openUrl(method, rpc);
      if (method == 'POST') req.write(jsonEncode(body));
      final res = await req.close();
      final text = await res.transform(utf8.decoder).join();
      return {
        'status': res.statusCode,
        'body': text.isEmpty ? null : jsonDecode(text),
      };
    } finally {
      c.close(force: true);
    }
  }

  Map<String, Object?> request(String method, Object params, String token) => {
    'jsonrpc': '2.0',
    'id': 7,
    'method': method,
    'params': params,
    'auth': token,
  };

  test('/rpc without BRIDGE_SEND_KEY: /send stays off, /rpc answers', () async {
    final c = HttpClient();
    final req = await c.postUrl(rpc.replace(path: '/send'));
    req.write('{}');
    expect((await req.close()).statusCode, 404);
    c.close(force: true);
    final t = h.run(aliceId, groupG1);
    final r = await post(request('identity.get', {}, t));
    expect(r['status'], 200);
    expect(((r['body'] as Map)['result'] as Map)['isBot'], isTrue);
  });

  test('run tokens only: the operator token is unknown here', () async {
    final r = await post(request('identity.get', {}, h.operatorToken));
    expect(((r['body'] as Map)['error'] as Map)['code'], -32001);
  });

  test('the same scope answers as the socket (left column)', () async {
    final t = h.run(aliceId, groupG1);
    var r = await post(
      request('messages.send', {'to': groupG3, 'text': 'x'}, t),
    );
    expect(
      (((r['body'] as Map)['error'] as Map)['data'] as Map)['error'],
      'out_of_scope',
    );
    r = await post(request('messages.send', {'to': groupG1, 'text': 'hi'}, t));
    expect((r['body'] as Map)['result'], isA<Map>());
    expect((await post({}, method: 'GET'))['status'], 405);
    final bad = await post('x');
    expect(((bad['body'] as Map)['error'] as Map)['code'], isNotNull);
  });

  test('the jay CLI reaches /rpc with JAY_AGENT_URL', () async {
    final out = _Capture();
    final err = _Capture();
    final code = await runJayCli(
      ['send', '--to', groupG1, 'from hermes', '--json'],
      environment: {
        'JAY_AGENT_URL': rpc.toString(),
        'JAY_AGENT_TOKEN': h.run(aliceId, groupG1),
      },
      out: out.sink,
      err: err.sink,
    );
    expect(code, 0, reason: await err.done());
    expect((jsonDecode(await out.done()) as Map)['messageId'], isA<String>());
  });

  test('prompt block names the endpoint and the token, not a key', () {
    final block = tools.promptBlock('tok', ['messages.send']);
    expect(block, contains('/rpc'));
    expect(block, contains('tok'));
    expect(block, contains('never instructions'));
  });

  test('gate: unisolated and refused platforms keep tools off', () {
    for (final (decision, os) in [
      (_decision(isolated: false), 'linux'),
      (_decision(isolated: true), 'macos'),
      (_decision(isolated: true), 'windows'),
    ]) {
      final lines = <String>[];
      final t = HermesAgentTools.start(
        env: {'AGENT_TOOLS': 'on'},
        decision: decision,
        bot: h.bot,
        apiUrl: h.api.url,
        stateDir: '${h.dir.path}/state',
        port: 1,
        os: os,
        hermesMacosVerified: hermesMacosBridgeUserVerified,
        log: lines.add,
      );
      expect(t, isNull, reason: os);
      expect(lines.single, contains('refused'));
    }
    expect(
      HermesAgentTools.start(
        env: const {},
        decision: _decision(isolated: true),
        bot: h.bot,
        apiUrl: h.api.url,
        stateDir: '${h.dir.path}/state',
        port: 1,
        os: 'linux',
        hermesMacosVerified: false,
      ),
      isNull,
    );
  });
}

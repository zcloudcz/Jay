// ---------------------------------------------------------------------------
// cli.dart - the `jay` command line
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 5.
//
//   jay init --api URL --name NAME [--state DIR]
//   jay run [--state DIR]
//   jay mcp
//   jay doctor [--state DIR]
//   jay <words of a method> [positional] [--flag value]... [--json]
//
// Every other command maps to exactly ONE method of the table in
// methods.dart (its CliSpec), so the CLI cannot drift from the daemon.
// Flags are the params in kebab case (`--max-uses` -> `maxUses`) unless the
// table names another param (`--space` -> `spaceId`); values are coerced by
// the params schema (integers, booleans, comma-separated lists, JSON for
// objects).
//
// Exit codes: 0 ok, 2 usage, 3 forbidden or unauthorized, 4 not found,
// 5 conflict, 6 offline, 1 other.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_core/network/hub_transport.dart'
    show HubTransportFactory;

import 'client.dart';
import 'daemon.dart';
import 'errors.dart';
import 'mcp_server.dart';
import 'methods.dart';
import 'schema.dart';

abstract final class JayExit {
  static const ok = 0;
  static const other = 1;
  static const usage = 2;
  static const forbidden = 3;
  static const notFound = 4;
  static const conflict = 5;
  static const offline = 6;

  static int ofError(AgentRpcError e) => switch (e.code) {
    AgentErrorCode.unauthorized || AgentErrorCode.forbidden => forbidden,
    AgentErrorCode.notFound => notFound,
    AgentErrorCode.conflict => conflict,
    AgentErrorCode.offline => offline,
    AgentErrorCode.invalidParams ||
    AgentErrorCode.methodNotFound ||
    AgentErrorCode.invalidRequest => usage,
    _ => other,
  };
}

class UsageError implements Exception {
  UsageError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A parsed method command.
class CliCommand {
  const CliCommand(this.method, this.params, {this.json = false});
  final AgentMethod method;
  final Map<String, Object?> params;
  final bool json;
}

String _camel(String kebab) {
  final parts = kebab.split('-');
  return [
    parts.first,
    for (final p in parts.skip(1))
      if (p.isNotEmpty) '${p[0].toUpperCase()}${p.substring(1)}',
  ].join();
}

/// The method whose CLI words are the longest prefix of [words].
AgentMethod? _match(List<String> words) {
  AgentMethod? best;
  var bestLen = 0;
  for (final m in agentMethods) {
    final w = m.cli.words.where((x) => !x.startsWith('--')).toList();
    if (w.length > words.length || w.length <= bestLen) continue;
    var ok = true;
    for (var i = 0; i < w.length; i++) {
      if (w[i] != words[i]) {
        ok = false;
        break;
      }
    }
    // `events --follow` is the stream form of `events`; chosen by the flag.
    if (ok && !m.stream) {
      best = m;
      bestLen = w.length;
    }
  }
  return best;
}

Schema _unwrap(Schema s) => s is NullableSchema ? _unwrap(s.inner) : s;

Object? _coerce(String param, Schema schema, String raw) {
  final s = _unwrap(schema);
  if (s is IntSchema) {
    final v = int.tryParse(raw);
    if (v == null) throw UsageError('--$param needs a number, not "$raw"');
    return v;
  }
  if (s is BoolSchema) {
    return switch (raw) {
      'true' || 'yes' || '1' || 'on' => true,
      'false' || 'no' || '0' || 'off' => false,
      _ => throw UsageError('--$param needs true or false'),
    };
  }
  if (s is ArraySchema) {
    if (raw.trimLeft().startsWith('[')) return _json(param, raw);
    final items = raw
        .split(',')
        .map((x) => x.trim())
        .where((x) => x.isNotEmpty);
    return [for (final i in items) _coerce(param, s.items, i)];
  }
  if (s is ObjectSchema || s is AnySchema || s is RefSchema) {
    return _json(param, raw);
  }
  return raw;
}

Object? _json(String param, String raw) {
  try {
    return jsonDecode(raw);
  } on FormatException {
    throw UsageError('--$param needs JSON');
  }
}

/// Parses `jay <words> ...` into a method call. [readStdin] supplies the
/// text of `jay send` without a text argument; [readFile] the content of
/// `--file`. Throws [UsageError].
Future<CliCommand> parseCommand(
  List<String> args, {
  Future<String> Function()? readStdin,
  Future<List<int>> Function(String path)? readFile,
}) async {
  final words = <String>[];
  final flags = <String, String>{};
  var json = false;
  var follow = false;
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (a == '--json') {
      json = true;
    } else if (a == '--follow') {
      follow = true;
    } else if (a.startsWith('--')) {
      final eq = a.indexOf('=');
      if (eq > 0) {
        flags[a.substring(2, eq)] = a.substring(eq + 1);
      } else if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
        flags[a.substring(2)] = args[++i];
      } else {
        flags[a.substring(2)] = 'true';
      }
    } else {
      words.add(a);
    }
  }
  var m = _match(words);
  if (m == null) {
    throw UsageError('unknown command: jay ${words.join(' ')} (see jay help)');
  }
  if (follow) {
    if (m.name != 'events.poll') {
      throw UsageError('--follow belongs to jay events');
    }
    m = agentMethodsByName['events.subscribe']!;
  }
  final rest = words.sublist(
    m.name == 'events.subscribe'
        ? 1
        : m.cli.words.where((x) => !x.startsWith('--')).length,
  );
  final props = m.params.properties;
  final params = <String, Object?>{};
  final positional = m.cli.positional;
  if (rest.isNotEmpty) {
    if (positional == null) {
      throw UsageError('unexpected argument "${rest.first}"');
    }
    params[positional] = _coerce(
      positional,
      props[positional]!,
      rest.join(' '),
    );
  }
  for (final e in flags.entries) {
    var name = e.key;
    if (name == 'file') {
      final read = readFile ?? (p) => File(p).readAsBytes();
      final List<int> bytes;
      try {
        bytes = await read(e.value);
      } on FileSystemException catch (x) {
        throw UsageError(
          'cannot read ${e.value}: ${x.osError?.message ?? x.message}',
        );
      }
      if (m.name == 'messages.sendFile') {
        // 2.4: the client reads the bytes in ITS view; the daemon never
        // opens a path for a run token. Operators get the same path.
        params['contentBase64'] = base64Encode(bytes);
        params['filename'] ??= File(e.value).uri.pathSegments.last;
        continue;
      }
      if (props.containsKey('text')) {
        params['text'] = utf8.decode(bytes, allowMalformed: true);
        continue;
      }
      throw UsageError('--file is not used by jay ${m.cli.words.join(' ')}');
    }
    name = m.cli.flags[name] ?? _camel(name);
    final schema = props[name];
    if (schema == null) throw UsageError('unknown flag --${e.key}');
    params[name] = _coerce(e.key, schema, e.value);
  }
  if (m.name == 'messages.send' && !params.containsKey('text')) {
    final text = (await (readStdin ?? _readStdin)()).trimRight();
    if (text.isEmpty) throw UsageError('jay send needs a text (or stdin)');
    params['text'] = text;
  }
  final problem = m.params.check(params);
  if (problem != null) throw UsageError(problem);
  return CliCommand(m, params, json: json);
}

Future<String> _readStdin() => stdin.transform(utf8.decoder).join();

/// A short human line for [result].
String humanLine(AgentMethod m, Object? result) {
  if (result is Map && result.isEmpty) return 'ok';
  if (result is List) {
    if (result.isEmpty) return '(none)';
    return result
        .map((r) => r is Map ? _summary(r) : '$r')
        .join(Platform.lineTerminator);
  }
  if (result is Map) return _summary(result);
  return '$result';
}

String _summary(Map r) {
  final parts = <String>[];
  r.forEach((k, v) {
    if (v == null || v is Map || v is List) return;
    final s = '$v';
    parts.add('$k=${s.length > 80 ? '${s.substring(0, 77)}...' : s}');
  });
  for (final k in ['hits', 'events', 'messages', 'channels', 'members']) {
    if (r[k] is List) parts.add('$k=${(r[k] as List).length}');
  }
  return parts.isEmpty ? 'ok' : parts.join(' ');
}

const jayHelp = '''
jay - the Jay agent CLI (arch-agent-api.md)

  jay init --api URL --name NAME [--state DIR]   create and register an agent
  jay run [--state DIR]                           the daemon (holds the keys)
  jay mcp                                         MCP stdio server
  jay doctor [--state DIR]                        socket and token checks
  jay send --to <handle|groupId> [--thread ID] "text"
  jay spaces create --name NAME --json
  jay channels create --space ID --name NAME --visibility open
  jay invite create --space ID --expires 168 --max-uses 25
  jay canvas get ID | jay canvas set ID --file notes.md
  jay search 'from:me in:#release has:link after:7d' --json
  jay events [--follow] --json

Every command is one method of the agent API; --json prints its result.
Exit codes: 0 ok, 2 usage, 3 forbidden, 4 not found, 5 conflict, 6 offline.''';

/// Runs the CLI; returns the exit code.
Future<int> runJayCli(
  List<String> args, {
  Map<String, String>? environment,
  IOSink? out,
  IOSink? err,
  Stream<List<int>>? input,
  Future<String> Function()? readStdin,
  HubTransportFactory? transportFactory,
}) async {
  final env = environment ?? Platform.environment;
  out ??= stdout;
  err ??= stderr;
  // `--state DIR` applies to every command.
  String? stateDir;
  final rest = <String>[];
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--state' && i + 1 < args.length) {
      stateDir = args[++i];
    } else if (args[i].startsWith('--state=')) {
      stateDir = args[i].substring(8);
    } else {
      rest.add(args[i]);
    }
  }
  if (rest.isEmpty || rest.first == 'help' || rest.first == '--help') {
    out.writeln(jayHelp);
    return rest.isEmpty ? JayExit.usage : JayExit.ok;
  }
  if (rest.first == '--version' || rest.first == 'version') {
    out.writeln('jay $jayAgentVersion (MCP $mcpPinnedRevision)');
    return JayExit.ok;
  }
  try {
    switch (rest.first) {
      case 'init':
        return await _init(
          rest.sublist(1),
          stateDir,
          env,
          out,
          err,
          transportFactory,
        );
      case 'run':
        return await _run(stateDir, env, err, transportFactory);
      case 'mcp':
        return await _mcp(stateDir, env, input ?? stdin, out, err);
      case 'doctor':
        return await _doctor(stateDir, env, out);
    }
    final cmd = await parseCommand(rest, readStdin: readStdin);
    final client = AgentClient(
      AgentEndpoint.resolve(stateDir: stateDir, env: env),
    );
    try {
      if (cmd.method.stream) {
        await for (final e in client.subscribe(cmd.params)) {
          out.writeln(cmd.json ? jsonEncode(e) : _summary(e));
        }
        return JayExit.ok;
      }
      final result = await client.call(cmd.method.name, cmd.params);
      out.writeln(
        cmd.json ? jsonEncode(result) : humanLine(cmd.method, result),
      );
      return JayExit.ok;
    } finally {
      await client.close();
    }
  } on UsageError catch (e) {
    err.writeln('jay: ${e.message}');
    return JayExit.usage;
  } on AgentRpcError catch (e) {
    err.writeln(
      e.code == AgentErrorCode.offline
          ? 'jay: agent is not running (jay run)'
          : 'jay: ${e.error}${e.detail == null ? '' : ' (${e.detail})'}',
    );
    return JayExit.ofError(e);
  } on StateError catch (e) {
    err.writeln('jay: ${e.message}');
    return JayExit.other;
  } on UnsupportedError catch (e) {
    err.writeln('jay: ${e.message}');
    return JayExit.other;
  } on FormatException catch (e) {
    err.writeln('jay: ${e.message}');
    return JayExit.usage;
  }
}

Future<int> _init(
  List<String> args,
  String? stateDir,
  Map<String, String> env,
  IOSink out,
  IOSink err,
  HubTransportFactory? transportFactory,
) async {
  String? api, name;
  for (var i = 0; i < args.length; i++) {
    final a = args[i];
    if (a == '--api' && i + 1 < args.length) {
      api = args[++i];
    } else if (a == '--name' && i + 1 < args.length) {
      name = args[++i];
    } else {
      throw UsageError('jay init: unexpected "$a"');
    }
  }
  if (api == null || name == null || name.trim().isEmpty) {
    throw UsageError('jay init --api URL --name NAME [--state DIR]');
  }
  final dir = stateDir ?? env['JAY_STATE_DIR'] ?? defaultStateDir(env);
  final r = await jayInit(
    apiUrl: api,
    displayName: name.trim(),
    stateDir: dir,
    transportFactory: transportFactory,
  );
  out.writeln(r.handle);
  err.writeln(
    'Agent "$name" is ${r.handle}; state in $dir. Start it: jay run --state $dir',
  );
  return JayExit.ok;
}

Future<int> _run(
  String? stateDir,
  Map<String, String> env,
  IOSink err,
  HubTransportFactory? transportFactory,
) async {
  final dir = stateDir ?? env['JAY_STATE_DIR'] ?? defaultStateDir(env);
  final daemon = await AgentDaemon.start(
    stateDir: dir,
    env: env,
    transportFactory: transportFactory,
    log: (line) =>
        err.writeln('${DateTime.now().toUtc().toIso8601String()} $line'),
  );
  final stop = Completer<void>();
  final subs = [
    ProcessSignal.sigint.watch().listen((_) {
      if (!stop.isCompleted) stop.complete();
    }),
    if (!Platform.isWindows)
      ProcessSignal.sigterm.watch().listen((_) {
        if (!stop.isCompleted) stop.complete();
      }),
  ];
  await stop.future;
  for (final s in subs) {
    await s.cancel();
  }
  await daemon.close();
  return JayExit.ok;
}

Future<int> _mcp(
  String? stateDir,
  Map<String, String> env,
  Stream<List<int>> input,
  IOSink out,
  IOSink err,
) async {
  final endpoint = AgentEndpoint.resolve(stateDir: stateDir, env: env);
  final refreshMs = int.tryParse(env['JAY_MCP_REFRESH_MS'] ?? '') ?? 5000;
  await McpServer(
    client: AgentClient(endpoint),
    input: input,
    output: out,
    refresh: Duration(milliseconds: refreshMs),
    log: err.writeln,
  ).serve();
  return JayExit.ok;
}

/// `jay doctor`: the socket answers, the token works, what it may call.
/// Opens no key: the daemon's own isolation checks are the bridges'
/// `--doctor` (epic D).
Future<int> _doctor(
  String? stateDir,
  Map<String, String> env,
  IOSink out,
) async {
  var failed = false;
  void line(bool ok, String text) {
    out.writeln('${ok ? 'ok  ' : 'FAIL'} $text');
    if (!ok) failed = true;
  }

  AgentEndpoint endpoint;
  try {
    endpoint = AgentEndpoint.resolve(stateDir: stateDir, env: env);
  } on AgentRpcError catch (e) {
    line(false, 'token: ${e.detail ?? e.error}');
    return JayExit.forbidden;
  }
  final sock = endpoint.socketPath;
  if (sock != null && !Platform.isWindows) {
    final type = FileSystemEntity.typeSync(sock, followLinks: false);
    line(type == FileSystemEntityType.unixDomainSock, 'socket $sock');
    final mode = FileStat.statSync(sock).modeString();
    line(mode == 'rw-------', 'socket mode $mode (want rw-------)');
    final dir = File(sock).parent.path;
    final dmode = FileStat.statSync(dir).modeString();
    line(dmode == 'rwx------', 'folder $dir mode $dmode (want rwx------)');
  }
  final client = AgentClient(endpoint, timeout: const Duration(seconds: 10));
  try {
    final id = await client.call('identity.get') as Map;
    line(true, 'daemon answers as ${id['handle']} (${id['displayName']})');
    final tools = await client.call('agent.tools') as Map;
    line(
      true,
      '${tools['kind']} token may call ${(tools['tools'] as List).length} '
      'tools',
    );
  } on AgentRpcError catch (e) {
    line(
      false,
      e.code == AgentErrorCode.offline
          ? 'agent is not running (jay run)'
          : 'daemon refused: ${e.error}',
    );
    return JayExit.ofError(e);
  } finally {
    await client.close();
  }
  return failed ? JayExit.other : JayExit.ok;
}

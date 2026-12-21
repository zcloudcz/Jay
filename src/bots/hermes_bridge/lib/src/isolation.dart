/// Key isolation for `hermes_bridge` (spec `2026-12-09-spaces/
/// arch-key-isolation.md` 2.0 and 2.2, "hermes_bridge" row).
///
/// Hermes is a model process with file tools. When it runs on this host as
/// the SAME OS user as the bridge, it can read the bridge's store, sessions
/// and key files, exactly like an unsandboxed CLI child. The bridge cannot
/// sandbox Hermes (it does not start it), so the boundary is the OS user:
/// the bridge compares the owner (uid) of the process that listens on
/// `HERMES_URL`'s port with its own, and checks that its state folder is
/// closed to everybody else. The outcome feeds the same mode decision as
/// every other bridge ([decideIsolation]).
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart';

/// Backend names reported to the owner (`isolation.backend`).
const hermesBackendBridgeUser = 'bridge-user';
const hermesBackendRemote = 'remote';
const hermesBackendSameUser = 'none';

/// Whether the separate-user check counts as verified on macOS. `lsof` as
/// a normal user lists only the user's own sockets there, so a foreign
/// listener is inferred from a successful connect; that rule has not run
/// on a real Mac yet (docs/acceptance/key-isolation.md, "Hermes with
/// --bridge-user": refused on macOS). Flip it with a recorded Mac run.
const hermesMacosBridgeUserVerified = false;

/// Where Hermes runs, from `HERMES_URL`.
enum HermesPlacement {
  /// Another host or container: no model process here (`not_applicable`).
  remote,

  /// This host (a loopback address or one of this host's own addresses).
  local,
}

/// The listener check: who owns the process behind `HERMES_URL`.
class HermesListener {
  const HermesListener({
    required this.placement,
    required this.host,
    required this.port,
    this.uid,
    this.foreign = false,
    this.how = '',
  });

  final HermesPlacement placement;
  final String host;
  final int port;

  /// The listening socket's owner, when the OS told us.
  final int? uid;

  /// True when the listener is known to belong to ANOTHER user although
  /// its uid is unknown (macOS: not in our own `lsof`, but it answers).
  final bool foreign;

  /// How the owner was found, for the log and `--doctor`.
  final String how;
}

/// The uid of this process (`getuid`), null on Windows or when libc has no
/// such call.
int? currentUid() {
  if (Platform.isWindows) return null;
  try {
    final getuid = DynamicLibrary.process()
        .lookupFunction<Uint32 Function(), int Function()>('getuid');
    return getuid();
  } catch (_) {
    return null;
  }
}

/// Host and port of [url] (`http` default 80, `https` 443).
({String host, int port}) hermesHostPort(String url) {
  final uri = Uri.parse(url.trim());
  final host = uri.host.isEmpty ? '127.0.0.1' : uri.host;
  final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
  return (host: host, port: port);
}

/// True for `localhost`, `127.0.0.0/8`, `::1`, `0.0.0.0`, `::` and the
/// IPv4-mapped loopback.
bool isLoopbackHost(String host) {
  final h = host.toLowerCase();
  if (h == 'localhost' || h.endsWith('.localhost')) return true;
  final a = InternetAddress.tryParse(h);
  if (a == null) return false;
  if (a.isLoopback) return true;
  if (h == '0.0.0.0' || h == '::') return true;
  return h.startsWith('::ffff:127.');
}

/// Decides [HermesPlacement]: loopback is local; another name or address
/// is local too when it resolves to one of this host's own interface
/// addresses (WHY: `http://<own LAN IP>:8642` is the same Hermes process
/// as `127.0.0.1:8642`; the spec's "not loopback = remote" would let that
/// spelling bypass the check). [resolve] and [localAddresses] are test
/// seams.
Future<({HermesPlacement placement, List<String> addresses})> hermesPlacement(
  String host, {
  Future<List<InternetAddress>> Function(String host)? resolve,
  Future<List<InternetAddress>> Function()? localAddresses,
}) async {
  if (isLoopbackHost(host)) {
    final a = InternetAddress.tryParse(host);
    return (
      placement: HermesPlacement.local,
      addresses: [if (a != null) a.address],
    );
  }
  List<InternetAddress> resolved;
  try {
    resolved = await (resolve ?? InternetAddress.lookup)(host);
  } on SocketException {
    // Not resolvable now: it is no address of this host either.
    return (placement: HermesPlacement.remote, addresses: const <String>[]);
  }
  final own = <String>{};
  try {
    final list = await (localAddresses ?? _interfaceAddresses)();
    own.addAll(list.map((a) => a.address));
  } on SocketException {
    // No interface list: only loopback counts as local.
  }
  final hits = [
    for (final a in resolved)
      if (a.isLoopback || own.contains(a.address)) a.address,
  ];
  return hits.isEmpty
      ? (placement: HermesPlacement.remote, addresses: const <String>[])
      : (placement: HermesPlacement.local, addresses: hits);
}

Future<List<InternetAddress>> _interfaceAddresses() async => [
  for (final i in await NetworkInterface.list(includeLoopback: true))
    ...i.addresses,
];

/// A listening TCP socket from `/proc/net/tcp` or `/proc/net/tcp6`.
class ProcListener {
  const ProcListener(this.address, this.port, this.uid);

  /// Dotted IPv4 or full IPv6 text (`InternetAddress.address`).
  final String address;
  final int port;
  final int uid;
}

/// Parses `/proc/net/tcp` (`v6: false`) or `/proc/net/tcp6` text: only
/// sockets in state LISTEN (`0A`). The kernel prints each 32-bit word of the
/// address in host byte order; [littleEndian] is the host's.
List<ProcListener> parseProcNetTcp(
  String text, {
  required bool v6,
  bool littleEndian = true,
}) {
  final out = <ProcListener>[];
  for (final line in text.split('\n').skip(1)) {
    final cols = line.trim().split(RegExp(r'\s+'));
    if (cols.length < 8 || cols[3] != '0A') continue;
    final local = cols[1].split(':');
    if (local.length != 2) continue;
    final port = int.tryParse(local[1], radix: 16);
    final uid = int.tryParse(cols[7]);
    final address = _procAddress(local[0], v6: v6, littleEndian: littleEndian);
    if (port == null || uid == null || address == null) continue;
    out.add(ProcListener(address, port, uid));
  }
  return out;
}

String? _procAddress(
  String hex, {
  required bool v6,
  required bool littleEndian,
}) {
  if (hex.length != (v6 ? 32 : 8)) return null;
  final bytes = <int>[];
  for (var w = 0; w < hex.length; w += 8) {
    final word = <int>[
      for (var i = 0; i < 8; i += 2)
        int.parse(hex.substring(w + i, w + i + 2), radix: 16),
    ];
    bytes.addAll(littleEndian ? word.reversed : word);
  }
  try {
    return InternetAddress.fromRawAddress(
      Uint8List.fromList(bytes),
      type: v6 ? InternetAddressType.IPv6 : InternetAddressType.IPv4,
    ).address;
  } catch (_) {
    return null;
  }
}

/// The owners of the sockets that a connection to [addresses]:[port] can
/// reach: an exact address match, a wildcard (`0.0.0.0`, `::`), or for an
/// IPv4 target the IPv4-mapped form on an IPv6 socket. An empty
/// [addresses] (`localhost`) matches every loopback address.
Set<int> listenerUids(
  List<ProcListener> listeners,
  int port,
  List<String> addresses,
) {
  bool matches(String a) {
    if (a == '0.0.0.0' || a == '::') return true;
    if (addresses.isEmpty) return isLoopbackHost(a);
    for (final t in addresses) {
      if (a == t || a == '::ffff:$t') return true;
    }
    return false;
  }

  return {
    for (final l in listeners)
      if (l.port == port && matches(l.address)) l.uid,
  };
}

/// Finds who listens on [port] (spec 2.2: Linux `/proc`, macOS `lsof`).
/// Polls for up to [wait] while nobody listens yet (WHY: with
/// `--bridge-user` both start at boot, and Hermes may come up a few
/// seconds after the bridge; "undeterminable" would otherwise refuse a
/// correct setup). [procRoot], [runLsof], [connect] and [os] are seams.
Future<HermesListener> findHermesListener(
  String url, {
  String? os,
  String procRoot = '/proc',
  Duration wait = Duration.zero,
  Duration pollEvery = const Duration(seconds: 1),
  Future<ProcessResult> Function(List<String> args)? runLsof,
  Future<bool> Function(String host, int port)? connect,
  Future<List<InternetAddress>> Function(String host)? resolve,
  Future<List<InternetAddress>> Function()? localAddresses,
  int? ownUid,
}) async {
  final hp = hermesHostPort(url);
  final placed = await hermesPlacement(
    hp.host,
    resolve: resolve,
    localAddresses: localAddresses,
  );
  if (placed.placement == HermesPlacement.remote) {
    return HermesListener(
      placement: HermesPlacement.remote,
      host: hp.host,
      port: hp.port,
      how: 'not an address of this host',
    );
  }
  final host =
      os ??
      (Platform.isWindows ? 'windows' : (Platform.isMacOS ? 'macos' : 'linux'));
  final deadline = DateTime.now().add(wait);
  while (true) {
    final found = switch (host) {
      'linux' => _linuxListener(
        procRoot,
        hp.port,
        placed.addresses,
        ownUid: ownUid,
      ),
      'macos' => await _macosListener(
        hp.host,
        hp.port,
        runLsof: runLsof,
        connect: connect,
      ),
      _ => null,
    };
    if (found != null) {
      return HermesListener(
        placement: HermesPlacement.local,
        host: hp.host,
        port: hp.port,
        uid: found.uid,
        foreign: found.foreign,
        how: found.how,
      );
    }
    if (host == 'windows' || !DateTime.now().isBefore(deadline)) {
      return HermesListener(
        placement: HermesPlacement.local,
        host: hp.host,
        port: hp.port,
        how: host == 'windows'
            ? 'listener owner not determinable on Windows'
            : 'nobody listens on port ${hp.port}',
      );
    }
    await Future<void>.delayed(pollEvery);
  }
}

({int? uid, bool foreign, String how})? _linuxListener(
  String procRoot,
  int port,
  List<String> addresses, {
  int? ownUid,
}) {
  final all = <ProcListener>[];
  for (final (name, v6) in [('tcp', false), ('tcp6', true)]) {
    try {
      final text = File('$procRoot/net/$name').readAsStringSync();
      all.addAll(
        parseProcNetTcp(
          text,
          v6: v6,
          littleEndian: Endian.host == Endian.little,
        ),
      );
    } on FileSystemException {
      // No IPv6 table (IPv6 off): the other one still counts.
    }
  }
  final uids = listenerUids(all, port, addresses);
  if (uids.isEmpty) return null;
  // Several sockets on the port (v4 and v6, or a second process): the
  // most dangerous owner wins (ours or root), so a shared one is never
  // hidden behind a separate one.
  // WHY ownUid: tests inject the uid; the runner's real uid must not leak in.
  final me = ownUid ?? currentUid();
  final uid = uids.contains(me) ? me : (uids.contains(0) ? 0 : uids.first);
  return (uid: uid, foreign: false, how: '/proc/net/tcp');
}

Future<({int? uid, bool foreign, String how})?> _macosListener(
  String host,
  int port, {
  Future<ProcessResult> Function(List<String> args)? runLsof,
  Future<bool> Function(String host, int port)? connect,
}) async {
  final args = ['-nP', '-iTCP:$port', '-sTCP:LISTEN', '-Fu'];
  ProcessResult? r;
  try {
    r =
        await (runLsof ??
            (a) => Process.run(
              '/usr/sbin/lsof',
              a,
              environment: childEnvironment(parent: Platform.environment),
              includeParentEnvironment: false,
            ))(args);
  } on ProcessException {
    r = null;
  }
  if (r != null) {
    for (final line in '${r.stdout}'.split('\n')) {
      if (line.startsWith('u')) {
        final uid = int.tryParse(line.substring(1).trim());
        if (uid != null) return (uid: uid, foreign: false, how: 'lsof');
      }
    }
  }
  // lsof of a normal user lists only the user's own sockets: none of ours
  // listens, so a listener that still answers belongs to another user.
  final answers = await (connect ?? _connects)(host, port);
  return answers
      ? (uid: null, foreign: true, how: 'not in own lsof, but it answers')
      : null;
}

Future<bool> _connects(String host, int port) async {
  try {
    final s = await Socket.connect(
      host,
      port,
      timeout: const Duration(seconds: 2),
    );
    s.destroy();
    return true;
  } on SocketException {
    return false;
  }
}

/// The listener check as a [ProbeReport]: passes only when Hermes runs as
/// another, non-root user AND none of the bridge's protected paths is open
/// to group or others (else that user could still read them).
ProbeReport hermesProbe(
  HermesListener listener, {
  required BotLayout layout,
  required Map<String, String> env,
  int? ownUid,
}) {
  final me = ownUid ?? currentUid();
  String? shared;
  if (listener.uid != null && listener.uid == me) {
    shared =
        'Hermes on port ${listener.port} runs as the same OS user as the '
        'bridge (uid $me)';
  } else if (listener.uid == 0) {
    shared =
        'Hermes on port ${listener.port} runs as root, which can read every '
        'file';
  } else if (listener.uid == null && !listener.foreign) {
    shared =
        'the owner of Hermes on port ${listener.port} could not be '
        'determined (${listener.how}); treated as the same user';
  }
  if (shared != null) return ProbeReport(error: shared);
  final open = [
    for (final p in [layout.stateDir, ...protectedPaths(layout, env)])
      if (isGroupOrWorldAccessible(p)) p,
  ];
  return ProbeReport(reachable: open.toSet().toList());
}

/// The fix named in a refusal (spec 2.2).
const hermesIsolationFix =
    'Run the bridge as its own OS user: rerun the setup command with '
    '--bridge-user <name> (Linux, macOS), or run the bridge and Hermes in '
    'separate containers with separate volumes '
    '(infra/bots/hermes-isolated.compose.yml).';

/// The outcome of [prepareHermesIsolation].
class HermesIsolation {
  const HermesIsolation({
    required this.decision,
    required this.listener,
    this.warnings = const [],
  });

  final IsolationDecision decision;
  final HermesListener listener;

  /// Lines for the start log.
  final List<String> warnings;

  /// Form fields of type secret/otp and the bridge's secrets file: only
  /// where Hermes cannot read the bridge's state (spec 2.0, `unisolated`).
  bool get allowsSecrets => decision.allowsModelSecrets;
}

/// Thrown for a refused start: exit with [isolationExitCode].
class HermesIsolationRefused implements Exception {
  const HermesIsolationRefused(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Decides the mode of this start (spec 2.0 for `hermes_bridge`): remote
/// Hermes = `not_applicable`; local Hermes under another non-root user with
/// a closed state folder = `verified` (backend `bridge-user`); otherwise a
/// NEW store (or one with the marker, or `ISOLATION=required`) is refused
/// and an OLD store runs `unisolated`. Throws [HermesIsolationRefused].
Future<HermesIsolation> prepareHermesIsolation(
  Map<String, String> env, {
  BotLayout? layout,
  bool? newStore,
  String? os,
  int? ownUid,
  String procRoot = '/proc',
  Duration? wait,
  Future<ProcessResult> Function(List<String> args)? runLsof,
  Future<bool> Function(String host, int port)? connect,
  Future<List<InternetAddress>> Function(String host)? resolve,
  Future<List<InternetAddress>> Function()? localAddresses,
}) async {
  final l = layout ?? BotLayout.fromEnvironment(env, defaultStore: 'bot.store');
  final url = (env['HERMES_URL']?.trim().isNotEmpty ?? false)
      ? env['HERMES_URL']!.trim()
      : 'http://127.0.0.1:8642';
  final host =
      os ??
      (Platform.isWindows ? 'windows' : (Platform.isMacOS ? 'macos' : 'linux'));
  final seconds = int.tryParse(env['HERMES_DETECT_SECONDS']?.trim() ?? '');
  final listener = await findHermesListener(
    url,
    os: host,
    procRoot: procRoot,
    wait:
        wait ??
        Duration(seconds: seconds != null && seconds >= 0 ? seconds : 30),
    runLsof: runLsof,
    connect: connect,
    resolve: resolve,
    localAddresses: localAddresses,
    ownUid: ownUid,
  );
  final local = listener.placement == HermesPlacement.local;
  final probe = local
      ? hermesProbe(listener, layout: l, env: env, ownUid: ownUid)
      : null;
  final separate = probe != null && probe.error == null;
  final backend = !local
      ? hermesBackendRemote
      : (separate ? hermesBackendBridgeUser : hermesBackendSameUser);
  var decision = decideIsolation(
    hasModelProcess: local,
    newStore: newStore ?? !File(l.storePath).existsSync(),
    markerPresent: hasIsolationMarker(l.storePath),
    setting: env['ISOLATION'],
    probe: probe,
    backend: backend,
    // Linux: the check above IS the boundary (uid + Unix modes). macOS:
    // inferred from lsof + connect, not yet run on a real Mac. Windows:
    // no check at all.
    backendVerified:
        host == 'linux' || (host == 'macos' && hermesMacosBridgeUserVerified),
  );
  if (decision.refused) {
    final why = probe == null
        ? decision.message
        : (probe.passed
              ? 'the separate-user check is not verified on this operating '
                    'system yet (docs/acceptance/key-isolation.md)'
              : probe.describe());
    throw HermesIsolationRefused(
      decision.message.startsWith('ISOLATION must')
          ? decision.message
          : 'Refusing to start: Hermes ($url) could read this bot\'s keys '
                'and state: $why. $hermesIsolationFix',
    );
  }
  final warnings = <String>[];
  if (decision.isUnisolated) {
    final why = probe?.passed ?? false
        ? 'the separate-user check is not verified on this operating system'
        : (probe?.describe() ?? 'ISOLATION=unisolated');
    decision = decision.withMessage(
      'WARNING: this bot runs UNISOLATED: Hermes ($url) can read the bot\'s '
      'keys and state ($why). Form secrets and agent tools stay off. '
      '$hermesIsolationFix',
    );
    warnings.add(decision.message);
  }
  if ((env['AGENT_TOOLS']?.trim() ?? '').isNotEmpty &&
      !decision.allowsAgentTools) {
    warnings.add(
      'AGENT_TOOLS stays off: agent tools need isolation status verified '
      '(now ${decision.status}).',
    );
  }
  return HermesIsolation(
    decision: decision,
    listener: listener,
    warnings: warnings,
  );
}

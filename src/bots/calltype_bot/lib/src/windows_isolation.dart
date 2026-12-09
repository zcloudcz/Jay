/// Windows mechanism of the key isolation (spec
/// `2026-12-09-spaces/arch-key-isolation.md` 3.3, first choice): every
/// model and action child runs under a dedicated local account
/// (`jaymodel_<slug>`, created by `jay-new-bot.ps1`) whose ACLs reach only
/// `work\` and the per-bot `login\<cli>\` folders, never `state\`.
///
/// HOW it starts: Windows has no `sudo`, and `CreateProcessWithLogonW`
/// returns raw handles, not a Dart [Process]. So the bridge starts ITSELF
/// as a small helper (`<bridge exe> --jay-logon-launch ...`, a normal
/// [Process] with pipes, K1 environment); the helper decrypts the model
/// account's password (DPAPI, readable only by the service user), calls
/// `CreateProcessWithLogonW` through `dart:ffi` with its own standard
/// handles and environment, puts the child into a kill-on-close job object
/// (killing the helper ends the whole model tree, also processes of the
/// other account that `taskkill /T` would not find) and exits with the
/// child's exit code.
///
/// STATUS: [windowsModelUserVerified] is false. Nothing here ran on a real
/// Windows machine yet; until the real probe passes there
/// (`llm_bridge/test/isolation_windows_test.dart`) a NEW bot with a CLI
/// provider or actions is refused and an old one runs `unisolated`.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'model_launcher.dart';

/// Status of the Windows dedicated model account (spec 3.3 first choice,
/// AC-D9). False until the REAL launcher passed the REAL probe on a real
/// Windows machine (`src/bots/llm_bridge/test/isolation_windows_test.dart`)
/// and that run is recorded with the Windows and CLI versions in
/// `docs/acceptance/key-isolation.md`; flip it in the same commit as that
/// row and the installer's `$WindowsIsolationVerified`. While false, CLI
/// providers and actions never start in mode `required` on Windows, also
/// when the probe on one machine passes.
const windowsModelUserVerified = false;

/// First argument that turns a bridge binary into the logon helper.
const logonLaunchFlag = '--jay-logon-launch';

/// Exit code of the helper when it could not start the child at all.
const logonLaunchFailedExitCode = 126;

/// The helper command of this process: the compiled bridge itself, or
/// `dart <script>` when it runs from source (tests, `dart run`).
List<String> defaultLogonHelper() {
  final exe = Platform.resolvedExecutable;
  final base = exe.split(RegExp(r'[\\/]')).last.toLowerCase();
  if (base == 'dart' || base == 'dart.exe') {
    return [exe, Platform.script.toFilePath()];
  }
  return [exe];
}

/// Joins Windows path parts with a backslash.
String windowsJoin(String dir, String name) =>
    dir.endsWith(r'\') || dir.endsWith('/') ? '$dir$name' : '$dir\\$name';

/// The profile variables of a model child. The account's own profile is
/// never loaded (spec 3.3) and the service user's profile is not granted,
/// so everything a CLI would put in its profile goes below the work folder
/// it may write: `USERPROFILE`, `HOME`, `APPDATA`, `LOCALAPPDATA`, `TEMP`,
/// `TMP`. Without this the K1 allowlist would hand over the SERVICE user's
/// profile paths, which the model account cannot open anyway.
Map<String, String> windowsModelProfileEnvironment(String workingDirectory) {
  final appData = windowsJoin(workingDirectory, '.appdata');
  final tmp = windowsJoin(workingDirectory, '.tmp');
  return {
    'USERPROFILE': workingDirectory,
    'HOME': workingDirectory,
    'APPDATA': windowsJoin(appData, 'Roaming'),
    'LOCALAPPDATA': windowsJoin(appData, 'Local'),
    'TEMP': tmp,
    'TMP': tmp,
  };
}

/// Windows, first choice of spec 3.3: the child runs as [user] through the
/// logon helper. The ACLs are the installer's (`work\` and `login\<cli>\`
/// Modify for [user], `state\` and the settings file for the service user
/// only, plus an explicit deny for [user]); the bridge only checks (K10)
/// that no path it hands over lies in protected state.
class WindowsLogonIsolation extends IsolationBackend {
  WindowsLogonIsolation({
    required this.user,
    required this.passwordFile,
    this.readOnly = const [],
    List<String>? helper,
    this.verified = windowsModelUserVerified,
    this.createFolders = true,
  }) : helper = helper ?? defaultLogonHelper();

  /// `MODEL_USER`: the local model account (`jaymodel_<slug>`).
  final String user;

  /// `MODEL_PASSWORD_FILE`, default `state\model.pwd`: the account's
  /// password as written by `ConvertFrom-SecureString` (hex of a DPAPI
  /// blob, CurrentUser scope), so only the service user can decrypt it.
  final String passwordFile;

  /// `SANDBOX_RO_PATHS` (`;`-separated on Windows): the CLI and interpreter
  /// folders the installer granted read access to.
  final List<String> readOnly;

  /// The helper command (the bridge binary, see [defaultLogonHelper]).
  final List<String> helper;

  @override
  final bool verified;

  /// Creates the profile folders below the work folder in [wrap] (off in
  /// pure plan tests).
  final bool createFolders;

  @override
  String get name => 'windows-user';

  @override
  LaunchPlan wrap(LaunchPlan plan, String workingDirectory) {
    final profile = windowsModelProfileEnvironment(workingDirectory);
    if (createFolders) {
      for (final d in {
        profile['APPDATA']!,
        profile['LOCALAPPDATA']!,
        profile['TEMP']!,
      }) {
        try {
          Directory(d).createSync(recursive: true);
        } on FileSystemException {
          // The child then fails on its own files, not on the launch.
        }
      }
    }
    return plan.copyWith(
      executable: helper.first,
      arguments: [
        ...helper.skip(1),
        logonLaunchFlag,
        '--user',
        user,
        '--password-file',
        passwordFile,
        '--',
        plan.executable,
        ...plan.arguments,
      ],
      environment: {...plan.environment, ...profile},
    );
  }

  /// What the model account may read besides the work and login folders
  /// (which [ModelLauncher.checkPlan] adds itself).
  @override
  Future<List<Mount>> mounts(LaunchPlan plan, String workingDirectory) async =>
      [for (final r in readOnly) Mount(r, r)];
}

/// The parsed helper arguments.
class LogonLaunchArgs {
  const LogonLaunchArgs({
    required this.user,
    required this.passwordFile,
    required this.command,
    this.domain = '.',
  });
  final String user;
  final String domain;
  final String passwordFile;
  final List<String> command;
}

/// Parses `--user U [--domain D] --password-file F -- CMD ARGS` (the flag
/// itself already removed). Throws [FormatException].
LogonLaunchArgs parseLogonLaunchArgs(List<String> args) {
  String? user, file;
  var domain = '.';
  var i = 0;
  for (; i < args.length; i++) {
    final a = args[i];
    if (a == '--') {
      i++;
      break;
    }
    if (i + 1 >= args.length) throw FormatException('missing value of $a');
    switch (a) {
      case '--user':
        user = args[++i];
      case '--domain':
        domain = args[++i];
      case '--password-file':
        file = args[++i];
      default:
        throw FormatException('unknown option $a');
    }
  }
  final command = args.sublist(i);
  if (user == null || user.isEmpty) throw const FormatException('no --user');
  if (file == null || file.isEmpty) {
    throw const FormatException('no --password-file');
  }
  if (command.isEmpty) throw const FormatException('no command after --');
  return LogonLaunchArgs(
    user: user,
    domain: domain,
    passwordFile: file,
    command: command,
  );
}

/// One argument quoted for the C runtime's command line parser (the rules
/// `CommandLineToArgvW` and the MSVC CRT use): quotes around anything with
/// a space, tab or quote; backslashes doubled only before a quote.
String quoteWindowsArgument(String arg) {
  if (arg.isNotEmpty && !arg.contains(RegExp(r'[ \t\n\v"]'))) return arg;
  final b = StringBuffer('"');
  var slashes = 0;
  for (final c in arg.split('')) {
    if (c == r'\') {
      slashes++;
      continue;
    }
    if (c == '"') {
      b.write(r'\' * (slashes * 2 + 1));
      b.write('"');
    } else {
      b.write(r'\' * slashes);
      b.write(c);
    }
    slashes = 0;
  }
  b.write(r'\' * (slashes * 2));
  b.write('"');
  return b.toString();
}

/// The `lpCommandLine` of [command].
String windowsCommandLine(List<String> command) =>
    command.map(quoteWindowsArgument).join(' ');

/// The `lpEnvironment` block of [env] (with `CREATE_UNICODE_ENVIRONMENT`):
/// `NAME=value\0` sorted without case, as Windows expects, then one more
/// `\0`.
String windowsEnvironmentBlock(Map<String, String> env) {
  final names = env.keys.where((k) => k.isNotEmpty && !k.contains('=')).toList()
    ..sort((a, b) => a.toUpperCase().compareTo(b.toUpperCase()));
  final b = StringBuffer();
  for (final n in names) {
    b
      ..write(n)
      ..write('=')
      ..write(env[n])
      ..write('\u0000');
  }
  if (names.isEmpty) b.write('\u0000');
  b.write('\u0000');
  return b.toString();
}

/// The DPAPI blob of a `ConvertFrom-SecureString` output (hex text).
/// Throws [FormatException] for anything else (a key-based export starts
/// with `76492d1116743f04`, a base64 header, and is refused: it would need
/// a key next to it).
List<int> parseSecureStringExport(String text) {
  final t = text.trim();
  if (t.isEmpty || t.length.isOdd || !RegExp(r'^[0-9a-fA-F]+$').hasMatch(t)) {
    throw const FormatException('not a ConvertFrom-SecureString DPAPI export');
  }
  return [
    for (var i = 0; i < t.length; i += 2)
      int.parse(t.substring(i, i + 2), radix: 16),
  ];
}

/// The helper's `main`: starts the command of [args] as the model account
/// and returns its exit code ([logonLaunchFailedExitCode] when it could not
/// start it). Windows only.
int runLogonLaunch(List<String> args, {void Function(String)? error}) {
  final err = error ?? (String s) => stderr.writeln('jay-logon-launch: $s');
  if (!Platform.isWindows) {
    err('only on Windows');
    return logonLaunchFailedExitCode;
  }
  final LogonLaunchArgs a;
  try {
    a = parseLogonLaunchArgs(args);
  } on FormatException catch (e) {
    err(e.message);
    return logonLaunchFailedExitCode;
  }
  final List<int> blob;
  try {
    blob = parseSecureStringExport(File(a.passwordFile).readAsStringSync());
  } on FileSystemException catch (e) {
    err(
      'cannot read the model account password file ${a.passwordFile} '
      '(${e.osError?.message ?? e.message}); rerun the setup command.',
    );
    return logonLaunchFailedExitCode;
  } on FormatException catch (e) {
    err('${a.passwordFile}: ${e.message}; rerun the setup command.');
    return logonLaunchFailedExitCode;
  }
  return _Win32().launch(a, blob, err);
}

// --- Win32 through dart:ffi ---------------------------------------------------
// No package:ffi: LocalAlloc/LocalFree are the allocator, so calltype_bot
// keeps its dependency list. Every buffer that held the password is zeroed
// before it is freed.

final class _StartupInfo extends Struct {
  @Uint32()
  external int cb;
  external Pointer<Uint16> lpReserved;
  external Pointer<Uint16> lpDesktop;
  external Pointer<Uint16> lpTitle;
  @Uint32()
  external int dwX;
  @Uint32()
  external int dwY;
  @Uint32()
  external int dwXSize;
  @Uint32()
  external int dwYSize;
  @Uint32()
  external int dwXCountChars;
  @Uint32()
  external int dwYCountChars;
  @Uint32()
  external int dwFillAttribute;
  @Uint32()
  external int dwFlags;
  @Uint16()
  external int wShowWindow;
  @Uint16()
  external int cbReserved2;
  external Pointer<Uint8> lpReserved2;
  external Pointer<Void> hStdInput;
  external Pointer<Void> hStdOutput;
  external Pointer<Void> hStdError;
}

final class _ProcessInformation extends Struct {
  external Pointer<Void> hProcess;
  external Pointer<Void> hThread;
  @Uint32()
  external int dwProcessId;
  @Uint32()
  external int dwThreadId;
}

final class _DataBlob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

final class _BasicLimit extends Struct {
  @Int64()
  external int perProcessUserTimeLimit;
  @Int64()
  external int perJobUserTimeLimit;
  @Uint32()
  external int limitFlags;
  @IntPtr()
  external int minimumWorkingSetSize;
  @IntPtr()
  external int maximumWorkingSetSize;
  @Uint32()
  external int activeProcessLimit;
  @IntPtr()
  external int affinity;
  @Uint32()
  external int priorityClass;
  @Uint32()
  external int schedulingClass;
}

final class _IoCounters extends Struct {
  @Uint64()
  external int readOperationCount;
  @Uint64()
  external int writeOperationCount;
  @Uint64()
  external int otherOperationCount;
  @Uint64()
  external int readTransferCount;
  @Uint64()
  external int writeTransferCount;
  @Uint64()
  external int otherTransferCount;
}

final class _ExtendedLimit extends Struct {
  external _BasicLimit basic;
  external _IoCounters io;
  @IntPtr()
  external int processMemoryLimit;
  @IntPtr()
  external int jobMemoryLimit;
  @IntPtr()
  external int peakProcessMemoryUsed;
  @IntPtr()
  external int peakJobMemoryUsed;
}

typedef _CreateProcessWithLogonWNative =
    Int32 Function(
      Pointer<Uint16>,
      Pointer<Uint16>,
      Pointer<Uint16>,
      Uint32,
      Pointer<Uint16>,
      Pointer<Uint16>,
      Uint32,
      Pointer<Void>,
      Pointer<Uint16>,
      Pointer<_StartupInfo>,
      Pointer<_ProcessInformation>,
    );
typedef _CreateProcessWithLogonW =
    int Function(
      Pointer<Uint16>,
      Pointer<Uint16>,
      Pointer<Uint16>,
      int,
      Pointer<Uint16>,
      Pointer<Uint16>,
      int,
      Pointer<Void>,
      Pointer<Uint16>,
      Pointer<_StartupInfo>,
      Pointer<_ProcessInformation>,
    );
typedef _CryptUnprotectDataNative =
    Int32 Function(
      Pointer<_DataBlob>,
      Pointer<Pointer<Uint16>>,
      Pointer<_DataBlob>,
      Pointer<Void>,
      Pointer<Void>,
      Uint32,
      Pointer<_DataBlob>,
    );
typedef _CryptUnprotectData =
    int Function(
      Pointer<_DataBlob>,
      Pointer<Pointer<Uint16>>,
      Pointer<_DataBlob>,
      Pointer<Void>,
      Pointer<Void>,
      int,
      Pointer<_DataBlob>,
    );

const _lptr = 0x40; // LMEM_FIXED | LMEM_ZEROINIT
const _logonNoProfile = 0; // neither LOGON_WITH_PROFILE nor NETCREDENTIALS
const _createSuspended = 0x00000004;
const _createUnicodeEnvironment = 0x00000400;
const _startfUseShowWindow = 0x00000001;
const _startfUseStdHandles = 0x00000100;
const _cryptProtectUiForbidden = 0x1;
const _jobObjectExtendedLimitInformation = 9;
const _jobObjectLimitKillOnJobClose = 0x00002000;
const _infinite = 0xFFFFFFFF;
const _stdInput = 0xFFFFFFF6; // (DWORD)-10
const _stdOutput = 0xFFFFFFF5; // (DWORD)-11
const _stdError = 0xFFFFFFF4; // (DWORD)-12

class _Win32 {
  _Win32()
    : _kernel32 = DynamicLibrary.open('kernel32.dll'),
      _advapi32 = DynamicLibrary.open('advapi32.dll'),
      _crypt32 = DynamicLibrary.open('crypt32.dll');

  final DynamicLibrary _kernel32;
  final DynamicLibrary _advapi32;
  final DynamicLibrary _crypt32;
  final _allocated = <Pointer<Void>>[];

  late final _localAlloc = _kernel32
      .lookupFunction<
        Pointer<Void> Function(Uint32, IntPtr),
        Pointer<Void> Function(int, int)
      >('LocalAlloc');
  late final _localFree = _kernel32
      .lookupFunction<
        Pointer<Void> Function(Pointer<Void>),
        Pointer<Void> Function(Pointer<Void>)
      >('LocalFree');
  late final _getStdHandle = _kernel32
      .lookupFunction<
        Pointer<Void> Function(Uint32),
        Pointer<Void> Function(int)
      >('GetStdHandle');
  late final _getLastError = _kernel32
      .lookupFunction<Uint32 Function(), int Function()>('GetLastError');
  late final _closeHandle = _kernel32
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('CloseHandle');
  late final _createJobObject = _kernel32
      .lookupFunction<
        Pointer<Void> Function(Pointer<Void>, Pointer<Uint16>),
        Pointer<Void> Function(Pointer<Void>, Pointer<Uint16>)
      >('CreateJobObjectW');
  late final _setInformationJobObject = _kernel32
      .lookupFunction<
        Int32 Function(Pointer<Void>, Int32, Pointer<Void>, Uint32),
        int Function(Pointer<Void>, int, Pointer<Void>, int)
      >('SetInformationJobObject');
  late final _assignProcessToJobObject = _kernel32
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Void>),
        int Function(Pointer<Void>, Pointer<Void>)
      >('AssignProcessToJobObject');
  late final _resumeThread = _kernel32
      .lookupFunction<
        Uint32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('ResumeThread');
  late final _terminateProcess = _kernel32
      .lookupFunction<
        Int32 Function(Pointer<Void>, Uint32),
        int Function(Pointer<Void>, int)
      >('TerminateProcess');
  late final _waitForSingleObject = _kernel32
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Uint32),
        int Function(Pointer<Void>, int)
      >('WaitForSingleObject');
  late final _getExitCodeProcess = _kernel32
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Uint32>),
        int Function(Pointer<Void>, Pointer<Uint32>)
      >('GetExitCodeProcess');
  late final _createProcessWithLogonW = _advapi32
      .lookupFunction<_CreateProcessWithLogonWNative, _CreateProcessWithLogonW>(
        'CreateProcessWithLogonW',
      );
  late final _cryptUnprotectData = _crypt32
      .lookupFunction<_CryptUnprotectDataNative, _CryptUnprotectData>(
        'CryptUnprotectData',
      );

  Pointer<T> _alloc<T extends NativeType>(int bytes) {
    final p = _localAlloc(_lptr, bytes);
    if (p == nullptr) throw StateError('LocalAlloc failed');
    _allocated.add(p);
    return p.cast<T>();
  }

  Pointer<Uint16> _wide(String s) {
    final p = _alloc<Uint16>((s.length + 1) * 2);
    for (var i = 0; i < s.length; i++) {
      p[i] = s.codeUnitAt(i);
    }
    p[s.length] = 0;
    return p;
  }

  void _freeAll() {
    for (final p in _allocated) {
      _localFree(p);
    }
    _allocated.clear();
  }

  /// The password as a NUL-terminated wide string, decrypted with DPAPI
  /// (CurrentUser: fails for every account but the one that wrote it).
  Pointer<Uint16> _password(List<int> blob, void Function(String) err) {
    final input = _alloc<_DataBlob>(sizeOf<_DataBlob>());
    final data = _alloc<Uint8>(blob.length);
    for (var i = 0; i < blob.length; i++) {
      data[i] = blob[i];
    }
    input.ref
      ..cbData = blob.length
      ..pbData = data;
    final output = _alloc<_DataBlob>(sizeOf<_DataBlob>());
    final ok = _cryptUnprotectData(
      input,
      nullptr,
      nullptr,
      nullptr,
      nullptr,
      _cryptProtectUiForbidden,
      output,
    );
    if (ok == 0) {
      err(
        'cannot decrypt the model account password (DPAPI error '
        '${_getLastError()}): it was written by another Windows user; rerun '
        'the setup command as the bot\'s user.',
      );
      return nullptr;
    }
    // ConvertFrom-SecureString protects the UTF-16LE text without a NUL.
    final n = output.ref.cbData;
    final chars = n ~/ 2;
    final pw = _alloc<Uint16>((chars + 1) * 2);
    final src = output.ref.pbData;
    for (var i = 0; i < chars; i++) {
      pw[i] = src[2 * i] | (src[2 * i + 1] << 8);
    }
    pw[chars] = 0;
    for (var i = 0; i < n; i++) {
      src[i] = 0;
    }
    _localFree(src.cast());
    return pw;
  }

  int launch(LogonLaunchArgs a, List<int> blob, void Function(String) err) {
    Pointer<Uint16> pw = nullptr;
    var pwChars = 0;
    try {
      pw = _password(blob, err);
      if (pw == nullptr) return logonLaunchFailedExitCode;
      while (pw[pwChars] != 0) {
        pwChars++;
      }
      final si = _alloc<_StartupInfo>(sizeOf<_StartupInfo>());
      si.ref
        ..cb = sizeOf<_StartupInfo>()
        ..dwFlags = _startfUseStdHandles | _startfUseShowWindow
        ..wShowWindow =
            0 // SW_HIDE
        ..hStdInput = _getStdHandle(_stdInput)
        ..hStdOutput = _getStdHandle(_stdOutput)
        ..hStdError = _getStdHandle(_stdError);
      final pi = _alloc<_ProcessInformation>(sizeOf<_ProcessInformation>());
      // The helper's environment IS the child's: the launcher built it
      // from the K1 allowlist plus the plan's own variables.
      final env = _wide(windowsEnvironmentBlock(Platform.environment));
      final ok = _createProcessWithLogonW(
        _wide(a.user),
        _wide(a.domain),
        pw,
        _logonNoProfile,
        nullptr,
        _wide(windowsCommandLine(a.command)),
        _createSuspended | _createUnicodeEnvironment,
        env.cast(),
        _wide(Directory.current.path),
        si,
        pi,
      );
      final lastError = _getLastError();
      for (var i = 0; i < pwChars; i++) {
        pw[i] = 0;
      }
      if (ok == 0) {
        err(
          'CreateProcessWithLogonW as ${a.user} failed (error $lastError; '
          '1326 = wrong password, 1385 = no logon right): rerun the setup '
          'command.',
        );
        return logonLaunchFailedExitCode;
      }
      final process = pi.ref.hProcess;
      final thread = pi.ref.hThread;
      // Kill-on-close job: when this helper ends (also when the bridge
      // kills it on a timeout), Windows ends every process of the model
      // tree. Without the job the child, owned by another account, would
      // outlive the helper; so a failure here terminates it (fail closed).
      final job = _createJobObject(nullptr, nullptr);
      final info = _alloc<_ExtendedLimit>(sizeOf<_ExtendedLimit>());
      info.ref.basic.limitFlags = _jobObjectLimitKillOnJobClose;
      final jobOk =
          job != nullptr &&
          _setInformationJobObject(
                job,
                _jobObjectExtendedLimitInformation,
                info.cast(),
                sizeOf<_ExtendedLimit>(),
              ) !=
              0 &&
          _assignProcessToJobObject(job, process) != 0;
      if (!jobOk) {
        final e = _getLastError();
        _terminateProcess(process, logonLaunchFailedExitCode);
        _closeHandle(thread);
        _closeHandle(process);
        err('cannot put the model process into a job object (error $e).');
        return logonLaunchFailedExitCode;
      }
      _resumeThread(thread);
      _closeHandle(thread);
      _waitForSingleObject(process, _infinite);
      final code = _alloc<Uint32>(4);
      _getExitCodeProcess(process, code);
      _closeHandle(process);
      // The job handle stays open until this process exits, which ends
      // any grandchild the model left behind.
      return code.value;
    } finally {
      for (var i = 0; i < pwChars; i++) {
        pw[i] = 0;
      }
      _freeAll();
    }
  }
}

// --- probe on Windows ----------------------------------------------------------

String _psQuote(String s) => "'${s.replaceAll("'", "''")}'";

String _psArray(List<String> items) =>
    items.isEmpty ? '@()' : '@(${items.map(_psQuote).join(', ')})';

/// The Windows twin of the POSIX `probeScript` (K5): the same markers
/// (`L`, `W`, `R <index>`, `P handle`, `E <name>`, `END`), the targets
/// embedded as literals (it runs with `-EncodedCommand`, so no argument
/// quoting can break it). `P handle` = the child could open the bridge
/// process with full access (`Process.Handle`), the Windows form of the
/// process boundary check.
String windowsProbeScript({
  required int bridgePid,
  required String nonce,
  required List<String> listTargets,
  required List<String> writeTargets,
  required List<String> protected,
}) =>
    '''
\$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding \$false } catch {}
\$bridgePid = $bridgePid
\$nonce = ${_psQuote(nonce)}
\$list = ${_psArray(listTargets)}
\$write = ${_psArray(writeTargets)}
\$prot = ${_psArray(protected)}
foreach (\$p in \$list) {
  try { [IO.Directory]::GetFileSystemEntries(\$p) | Out-Null; "L \$p" } catch {}
}
foreach (\$t in \$write) {
  try { [IO.File]::WriteAllText([IO.Path]::Combine(\$t, ".jay-probe-write-\$nonce"), ''); "W \$t" } catch {}
}
for (\$i = 0; \$i -lt \$prot.Count; \$i++) {
  \$p = \$prot[\$i]
  try {
    if ([IO.Directory]::Exists(\$p)) { [IO.Directory]::GetFileSystemEntries(\$p) | Out-Null; "R \$i" }
    elseif ([IO.File]::Exists(\$p)) { \$f = [IO.File]::Open(\$p, 'Open', 'Read', 'ReadWrite, Delete'); \$f.Dispose(); "R \$i" }
  } catch {}
}
if (\$bridgePid -gt 0) {
  try { \$h = [System.Diagnostics.Process]::GetProcessById(\$bridgePid).Handle; if (\$h) { 'P handle' } } catch {}
}
Get-ChildItem env: | ForEach-Object { 'E ' + \$_.Name }
'END'
''';

/// The probe [LaunchPlan] on Windows: Windows PowerShell with the script
/// of [windowsProbeScript] as `-EncodedCommand` (UTF-16LE, base64).
LaunchPlan windowsProbePlan({
  required String systemRoot,
  required int bridgePid,
  required String nonce,
  required List<String> listTargets,
  required List<String> writeTargets,
  required List<String> protected,
  List<String> writable = const [],
  LaunchView view = LaunchView.model,
}) {
  final script = windowsProbeScript(
    bridgePid: bridgePid,
    nonce: nonce,
    listTargets: listTargets,
    writeTargets: writeTargets,
    protected: protected,
  );
  final bytes = <int>[];
  for (final u in script.codeUnits) {
    bytes
      ..add(u & 0xff)
      ..add(u >> 8);
  }
  return LaunchPlan(
    windowsJoin(systemRoot, r'System32\WindowsPowerShell\v1.0\powershell.exe'),
    [
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-EncodedCommand',
      base64.encode(bytes),
    ],
    writable: writable,
    view: view,
  );
}

// --- K10 with Windows paths ------------------------------------------------------

/// [path] as a comparable Windows path: `/` -> `\`, `.` and `..` resolved,
/// no trailing separator, lower case (NTFS compares without case). A UNC
/// prefix `\\` is kept.
String windowsPathKey(String path) {
  var p = path.replaceAll('/', r'\');
  final unc = p.startsWith(r'\\');
  final parts = <String>[];
  for (final s in p.split(r'\')) {
    if (s.isEmpty || s == '.') continue;
    if (s == '..') {
      if (parts.length > 1) parts.removeLast();
      continue;
    }
    parts.add(s);
  }
  p = parts.join(r'\');
  if (parts.length == 1 && p.endsWith(':')) p = '$p\\';
  return (unc ? r'\\' : '') + p.toLowerCase();
}

/// [windowsPathKey] of the real path: junctions and symbolic links
/// resolved when running on Windows (elsewhere the text is all there is).
String windowsRealPathKey(String path) {
  if (Platform.isWindows) {
    try {
      final type = FileSystemEntity.typeSync(path);
      if (type != FileSystemEntityType.notFound) {
        return windowsPathKey(
          type == FileSystemEntityType.directory
              ? Directory(path).resolveSymbolicLinksSync()
              : File(path).resolveSymbolicLinksSync(),
        );
      }
    } on FileSystemException {
      // Fall back to the text.
    }
  }
  return windowsPathKey(path);
}

/// True when [path] is [dir] or lies below it (both [windowsPathKey]s).
bool windowsWithin(String path, String dir) =>
    path == dir || path.startsWith(dir.endsWith(r'\') ? dir : '$dir\\');

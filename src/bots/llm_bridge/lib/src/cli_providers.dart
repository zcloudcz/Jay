import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart'
    show
        IsolationException,
        LaunchPlan,
        ModelLauncher,
        SteerSupport,
        restrictMode;

import 'agent_tools.dart';
import 'http_providers.dart' show normalizeTurns;
import 'os_process.dart';
import 'provider.dart';

/// Renders a conversation as one prompt for a CLI that takes a single
/// message per run (no session is kept between runs, see the providers).
String transcriptPrompt(List<ChatTurn> conversation, {String? instructions}) {
  final turns = normalizeTurns(conversation);
  final b = StringBuffer();
  if (instructions != null && instructions.trim().isNotEmpty) {
    b
      ..writeln('[Instructions]')
      ..writeln(instructions.trim())
      ..writeln();
  }
  if (turns.length == 1 && b.isEmpty) return turns.single.text;
  if (turns.length > 1) {
    b.writeln('Conversation so far, oldest first:');
    b.writeln();
  }
  for (final t in turns) {
    b
      ..writeln(t.role == 'user' ? '[User]' : '[Assistant]')
      ..writeln(t.text)
      ..writeln();
  }
  b.write(
    'Reply to the last [User] message as the assistant. Write only the '
    'reply text.',
  );
  return b.toString();
}

/// Runs a local, already signed-in vendor CLI as a subprocess.
///
/// WHY a subprocess and never a token: Anthropic does not allow third-party
/// apps to collect, store or route Claude.ai subscription credentials
/// (code.claude.com/docs/en/legal-and-compliance). The owner installs the
/// unmodified CLI and signs in through the vendor's own flow; this bridge
/// only starts it for the owner's own messages and never reads its login.
///
/// The prompt goes through stdin, not argv: argv is visible to every user
/// of the machine (`ps`) and limited to ~32 KB on Windows.
abstract class CliProvider implements LlmProvider, SteerCapable {
  CliProvider({
    required this.executable,
    required this.workDir,
    this.model,
    this.timeoutKill = const Duration(seconds: 5),
    this.loginDir,
    ModelLauncher? launcher,
    HostOs? os,
  }) : os = os ?? HostOs.current,
       launcher = launcher ?? ModelLauncher();

  /// Starts the CLI inside the bot's isolation with the K1 environment
  /// (spec arch-key-isolation K4). The default only cleans the environment.
  final ModelLauncher launcher;

  /// The per-bot login folder of this CLI (`<bot>/login/claude`, K9), or
  /// null for the CLI's own default (an old install).
  final String? loginDir;

  /// The variable that points the CLI at [loginDir].
  String get loginEnvName;

  /// Whose process rules apply (a seam: tests check the Windows launcher on
  /// any host).
  final HostOs os;

  final String executable;

  /// An empty directory the CLI runs in: it must not pick up a project's
  /// settings, hooks or MCP servers from wherever the service started.
  final String workDir;
  final String? model;
  final Duration timeoutKill;

  /// Arguments of one run, public for tests. [images] are the current
  /// turn's images; [imageFiles] their paths when [imagesAsFiles].
  List<String> arguments(
    String system, {
    List<ChatImage> images = const [],
    List<String> imageFiles = const [],
  });

  /// Whether this CLI takes images as files (written into [workDir] for
  /// the run and deleted after it) rather than in its stdin.
  bool get imagesAsFiles => false;

  /// The stdin text of one run.
  String stdinText(List<ChatTurn> conversation, String system);

  /// The answer from the process output, or throws [LlmException].
  String parseOutput(String stdout, String stderr, int exitCode);

  String get cliName;

  /// One-shot runs: a steer waits for its own turn (3.3).
  @override
  SteerSupport get steerSupport => SteerSupport.queue;

  /// The run keeps stdin open for further user messages ([steerLine]) until
  /// [isFinalLine] sees the end of the turn (`native` steering).
  bool get keepsStdinOpen => false;

  /// One further user message on stdin, with its line end.
  String steerLine(String text) => throw UnsupportedError('no steering');

  /// The stdout line that ends the turn (stdin is closed then).
  bool isFinalLine(String line) => false;

  @override
  Stream<String> reply(List<ChatTurn> conversation, {required String system}) {
    late final StreamController<String> controller;
    Process? process;
    var finished = false;
    final imageFiles = <String>[];
    Future<void> run() async {
      try {
        await Directory(workDir).create(recursive: true);
        // AGENT_TOOLS (arch-agent-api.md 6): this run's jay tools, if any.
        final tools = agentTools;
        final sys = tools == null ? system : '$system\n\n${tools.promptBlock}';
        await prepare(sys);
        final images = currentImages(conversation);
        if (imagesAsFiles) imageFiles.addAll(await _writeImages(images));
        // A model running as another OS user (Docker) must read them.
        for (final f in [...preparedFiles, ...imageFiles]) {
          await launcher.share(f);
        }
        final args = arguments(sys, images: images, imageFiles: imageFiles);
        final LaunchPlan plan;
        try {
          plan = launchPlan(args);
        } on ArgumentError catch (e) {
          throw LlmException('$cliName cannot be started: ${e.message}');
        }
        final login = loginDir;
        try {
          process = await launcher.start(
            plan.copyWith(
              environment: {
                ...plan.environment,
                loginEnvName: ?login,
                // The run token and the socket: the only Jay variables.
                ...?tools?.environment,
              },
              writable: login == null ? plan.writable : [login],
            ),
            workingDirectory: workDir,
          );
        } on IsolationException catch (e) {
          throw LlmException('$cliName cannot be started: ${e.message}');
        } on ProcessException catch (e) {
          throw LlmException(
            '$cliName or its interpreter cannot be started ($executable: '
            '${e.message}). Install it and sign in on this computer, or '
            'check the bot service PATH (rerun the setup command).',
          );
        }
        final p = process!;
        final steer = keepsStdinOpen ? currentSteerChannel : null;
        final Future<String> out;
        var stdinOpen = true;
        Future<void> closeStdin() async {
          if (!stdinOpen) return;
          stdinOpen = false;
          steer?.writer = null;
          await p.stdin.close().catchError((Object _) {});
        }

        if (steer == null) {
          out = p.stdout.transform(processOutputDecoder).join();
        } else {
          // Native steering (3.3): read line by line, keep stdin open for
          // further user messages until the turn's final line.
          final lines = StringBuffer();
          out = p.stdout
              .transform(processOutputDecoder)
              .transform(const LineSplitter())
              .map((line) {
                lines.writeln(line);
                if (isFinalLine(line)) unawaited(closeStdin());
                return line;
              })
              .drain<void>()
              .then((_) => lines.toString());
        }
        final err = p.stderr.transform(processOutputDecoder).join();
        p.stdin.add(utf8.encode(stdinText(conversation, sys)));
        if (steer == null) {
          await closeStdin();
        } else {
          await p.stdin.flush().catchError((Object _) {});
          steer.writer = (text) async {
            if (!stdinOpen || finished) return false;
            p.stdin.add(utf8.encode(steerLine(text)));
            await p.stdin.flush();
            return true;
          };
        }
        final code = await p.exitCode;
        await closeStdin();
        finished = true;
        if (controller.isClosed) return;
        final answer = parseOutput(
          normalizeNewlines(await out),
          normalizeNewlines(await err),
          code,
        );
        controller.add(answer);
      } catch (e, st) {
        if (!controller.isClosed) controller.addError(e, st);
      } finally {
        finished = true;
        await _deleteAll(imageFiles);
        if (!controller.isClosed) unawaited(controller.close());
      }
    }

    controller = StreamController<String>(
      onListen: run,
      // The bridge cancels on its timeout: the CLI must not keep running
      // (and spending the owner's quota) for an answer nobody waits for.
      onCancel: () {
        final p = process;
        if (p != null && !finished) {
          unawaited(
            killProcessTree(
              p,
              os: os,
              grace: timeoutKill,
              exited: () => finished,
            ),
          );
        }
      },
    );
    return controller.stream;
  }

  /// The agent tools of the turn in progress for this CLI's work folder,
  /// or null (tools off, an `ask` turn, no socket here).
  AgentToolsView? get agentTools => currentAgentTools?.view(workDir);

  /// How one run starts on [os] (public for tests): directly, or a
  /// Windows `.cmd`/`.bat` through cmd.exe (see [planLaunch]).
  LaunchPlan launchPlan(List<String> args) =>
      planLaunch(executable, args, os: os);

  /// Hook before the process starts (e.g. writing the system prompt file).
  Future<void> prepare(String system) async {}

  /// Files [prepare] wrote into [workDir] for the CLI.
  List<String> get preparedFiles => const [];

  /// The images of the turn being answered (the last user turn).
  static List<ChatImage> currentImages(List<ChatTurn> conversation) {
    final turns = normalizeTurns(conversation);
    return turns.isEmpty || turns.last.role != 'user'
        ? const []
        : turns.last.images;
  }

  static var _imageCounter = 0;

  /// Writes [images] into [workDir] (the only folder the sandboxed CLI is
  /// sure to see) under unique names, owner-only where the OS allows.
  Future<List<String>> _writeImages(List<ChatImage> images) async {
    final paths = <String>[];
    try {
      for (final image in images) {
        final path =
            '$workDir${os.pathSeparator}jay-image-'
            '${DateTime.now().microsecondsSinceEpoch}-${_imageCounter++}.'
            '${image.extension}';
        paths.add(path);
        await File(path).writeAsBytes(image.bytes, flush: true);
        await restrictMode(path);
      }
    } catch (_) {
      await _deleteAll(paths);
      rethrow;
    }
    return paths;
  }

  static Future<void> _deleteAll(List<String> paths) async {
    for (final path in paths) {
      try {
        await File(path).delete();
      } on FileSystemException {
        // Never written or already gone.
      }
    }
  }

  static String excerpt(String text, [int max = 300]) {
    final t = text.trim();
    return t.length <= max ? t : '...${t.substring(t.length - max)}';
  }

  /// Short CLI name for error messages ("Codex").
  String get shortName;

  /// What the owner runs to sign in again.
  String get loginHint;

  /// Output of this CLI that means "not signed in / login expired".
  RegExp get authError;

  /// The shell, `env` or Windows' cmd could not find the CLI or the
  /// interpreter in its shebang (`#!/usr/bin/env node` without node on the
  /// service PATH): exit 127 (126: found but not executable) or their
  /// "not found" texts. Never a login problem.
  static final _launchError = RegExp(
    r'(^|\n)\s*(\S*/)?env: [^\n]*(No such file or directory|not found)'
    r'|bad interpreter'
    r'|(^|\n)\S*sh: [^\n]*not found'
    r'|is not recognized as an internal or external command',
    caseSensitive: false,
  );

  /// 9009: cmd.exe's "command not found", whose text is localized.
  static bool isLaunchFailure(int exitCode, String output) =>
      exitCode == 127 ||
      exitCode == 126 ||
      exitCode == 9009 ||
      _launchError.hasMatch(output);

  /// The error for a run that exited with [exitCode]: launch problem,
  /// login problem, or a neutral failure with an excerpt of the output.
  LlmException failure(int exitCode, String stdout, String stderr) {
    final output = stderr.trim().isEmpty ? stdout : stderr;
    final detail = excerpt(output);
    if (isLaunchFailure(exitCode, output)) {
      return LlmException(
        'The $cliName or its interpreter (node) cannot be started; check '
        'the bot service PATH (rerun the setup command). '
        'Exit code $exitCode: $detail',
      );
    }
    if (authError.hasMatch(output)) {
      return LlmException(
        '$shortName exited with code $exitCode: $detail '
        '(is it signed in? $loginHint)',
      );
    }
    return LlmException('$shortName failed with exit code $exitCode: $detail');
  }

  @override
  Future<void> close() async {}
}

/// `claude -p` (Claude Code print mode) with the owner's own login.
///
/// Flags per code.claude.com/docs/en/cli-reference (checked 2026-11-09):
/// `-p` print mode, `--output-format json` (answer in `result`, failure in
/// `is_error`), `--system-prompt-file` replaces Claude Code's coding prompt
/// with the bot's, `--tools ""` disables every built-in tool (a chat
/// contact must not run commands on the owner's machine),
/// `--no-session-persistence` keeps the chats out of `~/.claude` (the
/// bridge keeps its own encrypted history), `--disable-slash-commands`
/// keeps skills out. NOT `--bare`: bare mode ignores the subscription
/// login and needs an API key.
class ClaudeCliProvider extends CliProvider {
  ClaudeCliProvider({
    super.os,
    super.executable = 'claude',
    required super.workDir,
    super.model,
    super.loginDir,
    super.launcher,
  });

  @override
  String get loginEnvName => 'CLAUDE_CONFIG_DIR';

  @override
  String get cliName => 'Claude Code (claude)';

  @override
  String get shortName => 'Claude Code';

  @override
  String get loginHint => 'Run `claude` once on this computer.';

  // Claude Code 2.x: "Not logged in · Please run /login", "Invalid API
  // key", "OAuth token has expired", API 401 authentication_error.
  @override
  RegExp get authError => RegExp(
    r'Not logged in|Please run /login|Invalid API key|authentication_error'
    r'|OAuth token (has )?expired|\b401\b',
    caseSensitive: false,
  );

  @override
  String get label => 'Claude Code CLI${model == null ? '' : ' $model'}';

  /// Claude Code versions for which a further user message on stdin in
  /// `-p --input-format stream-json --output-format stream-json` mode was
  /// OBSERVED to be consumed by the run in progress (arch-steering-model.md
  /// 3.3), each with a recorded transcript fixture in
  /// `test/fixtures/steer/`. Only these advertise `native`; any other
  /// version is `restart`.
  ///
  /// Empty on purpose (package S23 spike, 2026-12-09, Claude Code 2.1.328,
  /// fixture `test/fixtures/steer/claude-2.1.328-not-native.json`): a second
  /// user line written while the first turn was still streaming was NOT
  /// consumed by that turn; Claude Code finished the first turn (its
  /// `result` lacks the second instruction), then ran the second line as
  /// a separate follow-up turn with its own `system init` and `result`.
  /// That is queueing inside the CLI, not steering. An empty list is the
  /// valid outcome the spec allows: the provider ships as `restart`.
  static const verifiedNativeSteer = <String>[];

  /// Set by [detectSteer] when the installed version is verified.
  bool nativeSteer = false;

  @override
  SteerSupport get steerSupport =>
      nativeSteer ? SteerSupport.native : SteerSupport.restart;

  @override
  bool get keepsStdinOpen => nativeSteer;

  /// `claude --version` (through the launcher, like every model run), or
  /// null when it cannot be read. `2.1.328 (Claude Code)` -> `2.1.328`.
  Future<String?> version() async {
    try {
      await Directory(workDir).create(recursive: true);
      final p = await launcher.start(
        launchPlan(['--version']),
        workingDirectory: workDir,
      );
      final out = p.stdout.transform(processOutputDecoder).join();
      unawaited(p.stderr.drain<void>());
      await p.stdin.close().catchError((Object _) {});
      final code = await p.exitCode.timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          p.kill();
          return -1;
        },
      );
      if (code != 0) return null;
      return RegExp(r'\d+\.\d+\.\d+').firstMatch(await out)?.group(0);
    } catch (_) {
      return null;
    }
  }

  /// Turns on `native` steering when the installed version is in
  /// [verified] (default [verifiedNativeSteer]); returns the level.
  Future<SteerSupport> detectSteer({
    List<String> verified = verifiedNativeSteer,
  }) async {
    final v = verified.isEmpty ? null : await version();
    nativeSteer = v != null && verified.contains(v);
    return steerSupport;
  }

  static String _userLine(List<Map<String, Object?>> content) =>
      '${jsonEncode({
        'type': 'user',
        'message': {'role': 'user', 'content': content},
      })}\n';

  @override
  String steerLine(String text) => _userLine([
    {'type': 'text', 'text': text},
  ]);

  @override
  bool isFinalLine(String line) {
    if (!line.contains('"result"')) return false;
    try {
      final json = jsonDecode(line);
      return json is Map && json['type'] == 'result';
    } on FormatException {
      return false;
    }
  }

  String get _systemFile => '$workDir${os.pathSeparator}system-prompt.txt';

  @override
  Future<void> prepare(String system) =>
      File(_systemFile).writeAsString(system, flush: true);

  @override
  List<String> get preparedFiles => [_systemFile];

  /// With images the run switches to stream-json input (one user message
  /// with image blocks); Claude Code requires stream-json output and
  /// `--verbose` with it. Verified with Claude Code 2.1.319 in print mode
  /// (spec 2026-11-10-bot-media M5). Text-only turns keep plain stdin.
  @override
  List<String> arguments(
    String system, {
    List<ChatImage> images = const [],
    List<String> imageFiles = const [],
  }) => [
    '-p',
    if (images.isEmpty && !nativeSteer) ...[
      '--output-format',
      'json',
    ] else ...[
      '--input-format',
      'stream-json',
      '--output-format',
      'stream-json',
      '--verbose',
    ],
    '--system-prompt-file',
    _systemFile,
    '--tools',
    '',
    // AGENT_TOOLS: the jay MCP server and ONLY its tools; the variadic
    // flags are followed by another flag so nothing else is swallowed.
    ...?agentTools?.claudeArgs,
    '--no-session-persistence',
    '--disable-slash-commands',
    // A per-message choice (3.5) wins for this run.
    if (currentRunChoice?.model ?? model case final m?) ...['--model', m],
    if (currentRunChoice?.effort case final e?) ...['--effort', e],
  ];

  @override
  String stdinText(List<ChatTurn> conversation, String system) {
    final prompt = transcriptPrompt(conversation);
    final images = CliProvider.currentImages(conversation);
    if (images.isEmpty && !nativeSteer) return prompt;
    return '${jsonEncode({
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          for (final image in images) {
              'type': 'image',
              'source': {'type': 'base64', 'media_type': image.mediaType, 'data': image.base64Data},
            },
          {'type': 'text', 'text': prompt},
        ],
      },
    })}\n';
  }

  /// The `result` object: the whole stdout (`--output-format json`) or the
  /// last `type: result` line of a stream-json run.
  static Map? _resultObject(String stdout) {
    try {
      final decoded = jsonDecode(stdout.trim());
      if (decoded is Map) return decoded;
    } on FormatException {
      // stream-json: one object per line.
    }
    Map? last;
    for (final line in const LineSplitter().convert(stdout)) {
      if (line.trim().isEmpty) continue;
      try {
        final decoded = jsonDecode(line);
        if (decoded is Map && decoded['type'] == 'result') last = decoded;
      } on FormatException {
        continue;
      }
    }
    return last;
  }

  @override
  String parseOutput(String stdout, String stderr, int exitCode) {
    final json = _resultObject(stdout);
    if (json != null) {
      final result = json['result'];
      if (json['is_error'] == true || exitCode != 0) {
        final text = result is String && result.isNotEmpty
            ? excerptOf(result)
            : '${json['subtype'] ?? 'exit code $exitCode'}';
        throw LlmException(
          'Claude Code failed: $text'
          '${authError.hasMatch(text) ? ' (is it signed in? $loginHint)' : ''}',
        );
      }
      if (result is String) return result;
    }
    if (exitCode != 0) throw failure(exitCode, stdout, stderr);
    throw LlmException(
      'Claude Code returned no JSON result: ${CliProvider.excerpt(stdout)}',
    );
  }

  static String excerptOf(String s) => CliProvider.excerpt(s);
}

/// `codex exec` (Codex CLI non-interactive mode) with the owner's own
/// ChatGPT login.
///
/// Flags per developers.openai.com/codex/noninteractive and the exec CLI
/// source (checked 2026-11-09): `exec` prints only the final agent message
/// to stdout (progress goes to stderr); `-` reads the prompt from stdin;
/// `--skip-git-repo-check` because the work dir is not a repository;
/// `--ephemeral` keeps the chats out of `~/.codex`; `--sandbox read-only`
/// (also the default) so the agent cannot change files; `--color never`
/// keeps escape codes out. Codex has no system prompt flag, so the bot's
/// prompt leads the stdin text.
class CodexCliProvider extends CliProvider {
  CodexCliProvider({
    super.os,
    super.executable = 'codex',
    required super.workDir,
    super.model,
    super.loginDir,
    super.launcher,
  });

  @override
  String get loginEnvName => 'CODEX_HOME';

  @override
  String get cliName => 'Codex CLI (codex)';

  @override
  String get shortName => 'Codex';

  @override
  String get loginHint => 'Run `codex login` on this computer.';

  // Codex 0.16x without a login: "unexpected status 401 Unauthorized:
  // Missing bearer or basic authentication"; an expired ChatGPT login
  // asks to sign in again / refresh the token.
  @override
  RegExp get authError => RegExp(
    r'\b401 Unauthorized\b|Missing bearer|Not logged in|codex login'
    r'|refresh token|token (has )?expired|sign in again',
    caseSensitive: false,
  );

  @override
  String get label => 'Codex CLI${model == null ? '' : ' $model'}';

  /// Images go as `--image=<file>` (one per image, `=` so the
  /// multi-value flag cannot swallow the `-` that follows); the files lie in
  /// the work dir, inside the bot's sandbox.
  @override
  List<String> arguments(
    String system, {
    List<ChatImage> images = const [],
    List<String> imageFiles = const [],
  }) => [
    'exec',
    '--skip-git-repo-check',
    '--ephemeral',
    '--sandbox',
    'read-only',
    '--color',
    'never',
    if (currentRunChoice?.model ?? model case final m?) ...['-m', m],
    // Codex reads the effort from its config; `-c` overrides it per run.
    if (currentRunChoice?.effort case final e?) ...[
      '-c',
      'model_reasoning_effort="$e"',
    ],
    for (final file in imageFiles) '--image=$file',
    // AGENT_TOOLS: the jay MCP server as per-run config overrides.
    ...?agentTools?.codexArgs,
    '-',
  ];

  @override
  bool get imagesAsFiles => true;

  @override
  String stdinText(List<ChatTurn> conversation, String system) =>
      transcriptPrompt(conversation, instructions: system);

  @override
  String parseOutput(String stdout, String stderr, int exitCode) {
    if (exitCode != 0) throw failure(exitCode, stdout, stderr);
    return stdout.trim();
  }
}

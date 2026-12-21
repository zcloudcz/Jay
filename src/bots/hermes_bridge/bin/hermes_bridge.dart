import 'dart:async';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:hermes_bridge/hermes_bridge.dart';

/// Entry point: a Jay contact whose replies come from a Hermes Agent.
/// Configuration is environment-only (see README) so the same image runs
/// anywhere and no secret ever lands in a file or an argument list.
///
/// Bot conversations and the local send endpoint:
/// - `PEER_BOT_HANDLES`   optional; only these bots may talk to this one
///                        (narrows the group setting, never widens it).
/// - `PEER_MAX_TURNS_CAP` ceiling for any group's bot-only exchange (default 50).
/// - `BRIDGE_SEND_KEY`    enables `POST http://127.0.0.1:$BRIDGE_PORT/send`
///                        and `/react` (Bearer key); unset = endpoint off.
/// - `BRIDGE_PORT`        port of that endpoint (default 8650).
/// `PEER_REPLY_LIMIT` / `PEER_REPLY_WINDOW_MINUTES` are obsolete (logged, ignored).
///
/// Agent messaging (all optional):
/// - `HERMES_STREAM`          `true` (default): stream turns over SSE; `false`
///                            = plain `/chat` (no progress, no approvals).
/// - `PROGRESS_AFTER_SECONDS` progress message after N s without an answer
///                            (default 8, 0 = never).
/// - `PROGRESS_EDIT_SECONDS`  min seconds between progress edits (default 5).
/// - `PROGRESS_MAX_EDITS`     progress edits per turn (default 30).
/// - `BOT_COMMANDS`           `cmd:description;cmd2:description` for the "/" menu.
/// - `HERMES_STEER`           `queue` (default), `native` (inject into the
///                            running Hermes run) or `interrupt` (the
///                            initiator's follow-up restarts the turn).
/// - `HERMES_MODELS`          `id:Label;id:Label` offered for one message.
/// - `HERMES_EFFORTS`         `low,medium,high` offered for one message.
/// - `REACTION_MODE`          what an owner's emoji reaction does: `silent`
///                            (default: one Hermes turn, answer not posted),
///                            `batch` (sent along with the next message),
///                            `reply` (normal turn, answer posted), `off`.
/// - `ACK_REACTIONS`          `on` (default): 👀 on every accepted message,
///                            then ✅ answered, 👍 silent, ❌ failed (or the
///                            `[react:EMOJI]` below); `off`: none.
///
/// Hermes may start an answer with a line `[react:EMOJI]` to react to the
/// owner's message (`[react:]` removes it; only that line = no text), see
/// README "The bot reacting".
///
/// Support bot (optional, see README "Bug reports from Jay users"):
/// - `REPORT_INTAKE_DIR`      directory for the app's bug report files from
///                            ANY Jay user (mode 700). Implies
///                            `BOT_INBOUND=open`. Unset = off.
///
/// Received files (all optional, see README "Voice messages, images and
/// files"):
/// - `MEDIA_MODE`             `on` (default) or `off` (the agent sees only the
///                            sender's fallback text, as before).
/// - `MEDIA_DIR`              where files are saved (default `media` next to
///                            BOT_STORE_PATH), mode 700.
/// - `MEDIA_MAX_BYTES`        larger files are not downloaded (default 200 MB).
/// - `MEDIA_RETENTION_DAYS`   saved files are deleted after N days (default 7).
/// - `STT_ELEVENLABS_API_KEY` ElevenLabs key for voice transcription;
///                            `ELEVENLABS_API_KEY` is read when it is unset.
///                            No key = a note instead of a transcript.
/// - `STT_MODEL`              ElevenLabs model (default `scribe_v2`).
/// - `STT_MAX_SECONDS` / `STT_MAX_BYTES` longer or larger audio is not
///                            transcribed (default 600 s / 25 MB).
/// - `IMAGE_INPUT`            `true` (default): images up to `IMAGE_MAX_BYTES`
///                            (default 5 MB) go to Hermes as image input;
///                            `false`: saved and passed as a path.
///
/// Sending files and voice replies (all optional, see README "Sending files
/// and voice replies"):
/// - `MEDIA_SEND`             `on` (default) or `off` (replies are text only).
/// - `MEDIA_SEND_ROOTS`       comma-separated directories files may be sent
///                            from (default: Hermes' media caches and scratch
///                            under HERMES_HOME (~/.hermes) plus MEDIA_DIR).
/// - `MEDIA_SEND_MAX_BYTES`   larger files are not sent (default 200 MB).
/// - `VOICE_REPLY_MODE`       `auto` (default: when the owner sent a voice
///                            message, asked for one, or the agent wrote
///                            `[voice]`), `always`, `off`.
/// - `VOICE_REPLY_WITH_TEXT`  `true` (default): a voice reply also posts the
///                            text; `false`: voice only.
/// - `ELEVENLABS_VOICE_ID`    voice for TTS; no voice id or no key = no TTS.
/// - `TTS_ELEVENLABS_API_KEY` TTS key; `ELEVENLABS_API_KEY` when unset.
/// - `TTS_MODEL`              default `eleven_v4`. `TTS_MAX_CHARS` default 2500.
/// - `FFMPEG_PATH` / `FFPROBE_PATH` voice conversion to AAC .m4a, waveform,
///                            thumbnails (default `ffmpeg` / `ffprobe` on PATH).
///
/// Timeouts (all optional):
/// - `HERMES_ASK_TIMEOUT_SECONDS` longest wait for a Hermes answer (plain
///                            `/chat`) or longest silence (stream); default
///                            300. `HERMES_TIMEOUT_SECONDS` is the older name
///                            of the same setting (used when the new one is
///                            unset).
/// - `JAY_SERVER_TIMEOUT_SECONDS` silence from the Jay hub after which the
///                            session counts as dead and is reconnected
///                            (default 60, minimum 20; the hub pings every 15 s).
///
/// Key isolation (spec 2026-12-09-spaces/arch-key-isolation 2.0, 2.2):
/// - every secret `<NAME>` (`BOT_STORE_KEY`, `HERMES_API_KEY`,
///   `BRIDGE_SEND_KEY`, the ElevenLabs keys) is read from the file named by
///   `<NAME>_FILE` first; a plain variable still works and logs one warning.
/// - `ISOLATION`              `required` or `unisolated` (operator override).
/// - `HERMES_DETECT_SECONDS`  how long to wait for a local Hermes to listen
///                            before its owner counts as unknown (default 30).
/// - `--doctor`               prints folder modes, secrets in the environment
///                            and who listens on HERMES_URL; exit 0 = all OK.
Future<void> main(List<String> args) async {
  // K6: every file the bridge writes is 600, every folder 700.
  restrictProcessUmask();
  final env = Platform.environment;
  String required(String name) {
    final value = env[name]?.trim() ?? '';
    if (value.isEmpty) {
      stderr.writeln('Missing required environment variable $name.');
      exit(64); // EX_USAGE
    }
    return value;
  }

  // K7: no key value in a log line.
  final scrub = <String>{};
  void log(String line) => stdout.writeln(
    '${DateTime.now().toUtc().toIso8601String()} ${scrubSecrets(line, scrub)}',
  );

  // K2: secrets from `<NAME>_FILE`, the plain variable as a fallback.
  final secretSettings = SecretSettings(env);
  String secret(String name) {
    try {
      return secretSettings.read(name) ?? '';
    } on StateError catch (e) {
      stderr.writeln('configuration error: ${e.message}');
      exit(78); // EX_CONFIG
    }
  }

  final hermesKey = secret('HERMES_API_KEY');
  final storeKeyText = secret('BOT_STORE_KEY');
  final sendKey = secret('BRIDGE_SEND_KEY');
  final sttKeyFile = secret('STT_ELEVENLABS_API_KEY');
  final ttsKeyFile = secret('TTS_ELEVENLABS_API_KEY');
  final elevenKey = secret('ELEVENLABS_API_KEY');
  scrub.addAll(secretSettings.values);
  final storeLayout = BotLayout.fromEnvironment(env, defaultStore: 'bot.store');

  if (args.contains('--doctor')) {
    final listener = await findHermesListener(
      env['HERMES_URL']?.trim().isNotEmpty == true
          ? env['HERMES_URL']!.trim()
          : 'http://127.0.0.1:8642',
    );
    final local = listener.placement == HermesPlacement.local;
    final probe = local
        ? hermesProbe(listener, layout: storeLayout, env: env)
        : null;
    final code = await runDoctor(
      layout: storeLayout,
      env: env,
      backend: const NoIsolation(),
      hasModelProcess: false,
    );
    if (!local) {
      stdout.writeln(
        'OK   Hermes is not on this host: isolation not_applicable',
      );
      exit(code);
    }
    final ok = probe!.passed;
    stdout.writeln(
      '${ok ? 'OK  ' : 'FAIL'} Hermes on port ${listener.port}: '
      '${ok ? 'another OS user (uid ${listener.uid ?? '?'}), state closed' : probe.describe()}',
    );
    exit(code == 0 && ok ? 0 : 1);
  }

  int positiveInt(String name, int fallback) {
    final raw = env[name]?.trim() ?? '';
    if (raw.isEmpty) return fallback;
    final value = int.tryParse(raw);
    if (value == null || value <= 0) {
      stderr.writeln('$name must be a positive integer, got "$raw".');
      exit(78); // EX_CONFIG
    }
    return value;
  }

  int nonNegativeInt(String name, int fallback) {
    final raw = env[name]?.trim() ?? '';
    if (raw.isEmpty) return fallback;
    final value = int.tryParse(raw);
    if (value == null || value < 0) {
      stderr.writeln('$name must be a non-negative integer, got "$raw".');
      exit(78); // EX_CONFIG
    }
    return value;
  }

  final streamRaw = (env['HERMES_STREAM'] ?? '').trim().toLowerCase();
  final useStream = !const {'false', '0', 'no', 'off'}.contains(streamRaw);
  final progress = ProgressSettings(
    after: Duration(seconds: nonNegativeInt('PROGRESS_AFTER_SECONDS', 8)),
    editInterval: Duration(seconds: nonNegativeInt('PROGRESS_EDIT_SECONDS', 5)),
    maxEdits: nonNegativeInt('PROGRESS_MAX_EDITS', 30),
  );
  // The operator's data note for the `ask:` disclosure
  // (arch-canvas-search-ask.md 3.3): an excerpt stays in the Hermes session.
  final BotRunDataNote? dataNote;
  try {
    dataNote = dataNoteFromEnv(env);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exit(78); // EX_CONFIG
  }
  final List<BotCommand> commands;
  try {
    commands = parseBotCommands(env['BOT_COMMANDS']);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exit(78); // EX_CONFIG
  }
  // Steering and per-message model (arch-steering-model.md 3.3, 3.5).
  final HermesSteer steer;
  final List<BotRunModel> runModels;
  final List<String> runEfforts;
  try {
    steer = parseHermesSteer(env['HERMES_STEER']);
    runModels = parseHermesModels(env['HERMES_MODELS']);
    runEfforts = parseHermesEfforts(env['HERMES_EFFORTS']);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exit(78); // EX_CONFIG
  }

  final ReactionMode reactionMode;
  try {
    reactionMode = parseReactionMode(env['REACTION_MODE']);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exit(78); // EX_CONFIG
  }

  bool flag(String name, {required bool fallback}) {
    final raw = (env[name] ?? '').trim().toLowerCase();
    if (raw.isEmpty) return fallback;
    if (const {'true', '1', 'yes', 'on'}.contains(raw)) return true;
    if (const {'false', '0', 'no', 'off'}.contains(raw)) return false;
    stderr.writeln('$name must be true/false (on/off), got "$raw".');
    exit(78); // EX_CONFIG
  }

  final ackReactions = flag('ACK_REACTIONS', fallback: true);
  final mediaOn = flag('MEDIA_MODE', fallback: true);
  final storePath = env['BOT_STORE_PATH']?.trim() ?? '';
  final mediaDirRaw = env['MEDIA_DIR']?.trim() ?? '';
  final mediaSettings = MediaSettings(
    dir: mediaDirRaw.isNotEmpty
        ? mediaDirRaw
        : '${File(storePath.isEmpty ? 'bot.store' : storePath).parent.path}'
              '/media',
    maxFileBytes: positiveInt('MEDIA_MAX_BYTES', 200 * 1000 * 1000),
    retention: Duration(days: positiveInt('MEDIA_RETENTION_DAYS', 7)),
    sttMaxBytes: positiveInt('STT_MAX_BYTES', 25 * 1000 * 1000),
    sttMaxDuration: Duration(seconds: positiveInt('STT_MAX_SECONDS', 600)),
    imageMaxBytes: positiveInt('IMAGE_MAX_BYTES', 5 * 1000 * 1000),
    imageInput: flag('IMAGE_INPUT', fallback: true),
  );
  final sttKeyName = sttKeyFile.isNotEmpty
      ? 'STT_ELEVENLABS_API_KEY'
      : 'ELEVENLABS_API_KEY';
  final sttKey = sttKeyFile.isNotEmpty ? sttKeyFile : elevenKey;
  final sttModel = (env['STT_MODEL'] ?? '').trim();
  final transcriber = sttKey.isEmpty
      ? null
      : ElevenLabsTranscriber(
          apiKey: sttKey,
          model: sttModel.isEmpty ? 'scribe_v2' : sttModel,
          baseUrl: env['STT_URL']?.trim().isNotEmpty == true
              ? env['STT_URL']!.trim()
              : 'https://api.elevenlabs.io',
        );

  final sendOn = flag('MEDIA_SEND', fallback: true);
  final VoiceReplyMode voiceMode;
  try {
    voiceMode = parseVoiceReplyMode(env['VOICE_REPLY_MODE']);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exit(78); // EX_CONFIG
  }
  final voiceWithText = flag('VOICE_REPLY_WITH_TEXT', fallback: true);
  final hermesHome = (env['HERMES_HOME'] ?? '').trim().isNotEmpty
      ? env['HERMES_HOME']!.trim()
      : '${env['HOME'] ?? ''}/.hermes';
  final rootsRaw = (env['MEDIA_SEND_ROOTS'] ?? '').trim();
  final sendRoots = rootsRaw.isNotEmpty
      ? rootsRaw.split(',').map((r) => r.trim()).where((r) => r.isNotEmpty)
      : [
          // Hermes' own media delivery roots (gateway MEDIA_DELIVERY_SAFE_ROOTS)
          // plus its scratch dir, and the bridge's received files.
          for (final d in const [
            'image_cache',
            'audio_cache',
            'video_cache',
            'document_cache',
            'browser_screenshots',
            'cache/images',
            'cache/audio',
            'cache/videos',
            'cache/documents',
            'cache/screenshots',
            'cache/generated',
            'cache/scratch',
          ])
            '$hermesHome/$d',
          mediaSettings.dir,
        ];
  for (final root in sendRoots) {
    if (!root.startsWith('/')) {
      stderr.writeln('MEDIA_SEND_ROOTS entries must be absolute, got "$root".');
      exit(78); // EX_CONFIG
    }
  }
  final sendMaxBytes = positiveInt('MEDIA_SEND_MAX_BYTES', 200 * 1000 * 1000);
  final ttsKeyName = ttsKeyFile.isNotEmpty
      ? 'TTS_ELEVENLABS_API_KEY'
      : 'ELEVENLABS_API_KEY';
  final ttsKey = ttsKeyFile.isNotEmpty ? ttsKeyFile : elevenKey;
  final voiceId = (env['ELEVENLABS_VOICE_ID'] ?? '').trim();
  final ttsModel = (env['TTS_MODEL'] ?? '').trim();
  final tts = ttsKey.isEmpty || voiceId.isEmpty
      ? null
      : ElevenLabsTts(
          apiKey: ttsKey,
          voiceId: voiceId,
          model: ttsModel.isEmpty ? 'eleven_v4' : ttsModel,
          baseUrl: env['TTS_URL']?.trim().isNotEmpty == true
              ? env['TTS_URL']!.trim()
              : 'https://api.elevenlabs.io',
        );
  final ttsMaxChars = positiveInt('TTS_MAX_CHARS', 2500);
  final ffmpegPath = (env['FFMPEG_PATH'] ?? '').trim();
  final ffprobePath = (env['FFPROBE_PATH'] ?? '').trim();

  // Bot-to-bot limits now come from each group's "Bot conversation" setting;
  // this is only the operator's ceiling over all of them.
  final peerTurnsCap = positiveInt('PEER_MAX_TURNS_CAP', 50);
  // The local POST /send endpoint (see README). No key = no endpoint.
  final sendPort = positiveInt('BRIDGE_PORT', 8650);

  // The new name wins and is validated; the old one keeps its old lenient
  // parsing (anything unusable = 300) so existing deployments start as before.
  final oldAskTimeout = int.tryParse(env['HERMES_TIMEOUT_SECONDS'] ?? '');
  final askTimeout = Duration(
    seconds: positiveInt(
      'HERMES_ASK_TIMEOUT_SECONDS',
      oldAskTimeout != null && oldAskTimeout > 0 ? oldAskTimeout : 300,
    ),
  );
  final hubTimeout = Duration(
    seconds: positiveInt('JAY_SERVER_TIMEOUT_SECONDS', 60),
  );
  if (hubTimeout < const Duration(seconds: 20)) {
    // Below ~1 missed server ping every healthy session would be dropped.
    stderr.writeln('JAY_SERVER_TIMEOUT_SECONDS must be at least 20.');
    exit(78); // EX_CONFIG
  }

  if (hermesKey.isEmpty) {
    stderr.writeln(
      'Missing required environment variable HERMES_API_KEY '
      '(or HERMES_API_KEY_FILE).',
    );
    exit(64); // EX_USAGE
  }
  final warning = secretSettings.warning;
  if (warning != null) log(warning);

  // `--owner-confirm <fingerprint>` (arch-delegation.md 2.1): offline.
  final confirmed = await runOwnerConfirm(
    args,
    storePath: required('BOT_STORE_PATH'),
    env: env,
    out: stdout.writeln,
  );
  if (confirmed != null) exit(confirmed);

  // Spec arch-key-isolation 2.0 and 2.2: a local Hermes is a model process
  // with file tools. Decide BEFORE the store is opened or created: a new
  // store next to a same-user Hermes must never come into existence.
  required('BOT_STORE_PATH');
  final newStore = !File(storeLayout.storePath).existsSync();
  final HermesIsolation isolation;
  try {
    isolation = await prepareHermesIsolation(env, layout: storeLayout);
  } on HermesIsolationRefused catch (e) {
    stderr.writeln(e.message);
    exit(isolationExitCode);
  }
  isolation.warnings.forEach(log);
  log(
    'Isolation: ${isolation.decision.status} (backend '
    '${isolation.decision.backend}, Hermes ${isolation.listener.how}).',
  );

  final hermes = HermesClient(
    baseUrl: env['HERMES_URL'] ?? 'http://127.0.0.1:8642',
    apiKey: hermesKey,
    timeout: askTimeout,
    stream: useStream,
    log: log,
  );

  final CallTypeBot bot;
  try {
    bot = await CallTypeBot.start(
      apiBaseUrl: required('CALLTYPE_API_URL'),
      storePath: required('BOT_STORE_PATH'),
      storeKeyBase64: storeKeyText.isEmpty ? null : storeKeyText,
      displayName: env['BOT_DISPLAY_NAME'] ?? 'Hermes',
      log: log,
      hubServerTimeout: hubTimeout,
    );
  } on StateError catch (error) {
    // Store key problems: a clear one-liner beats a stack trace.
    stderr.writeln(error.message);
    exit(78); // EX_CONFIG
  } catch (error) {
    // API unreachable on first registration. Exit non-zero and let the
    // container restart policy retry — there is nothing to serve yet.
    stderr.writeln('Cannot reach the CallType API: $error');
    exit(69); // EX_UNAVAILABLE
  }
  log('Bot ${bot.handle} starting — invite: ${bot.inviteLink}');
  // The store exists now; a new one is held to the protected mode from
  // here on (spec 2.0), and the owner sees the status (AC-D13).
  if (newStore) writeIsolationMarker(storeLayout.storePath);
  bot.isolation = isolation.decision;
  bot.mediaTools = BotMediaTools(
    ffmpeg: ffmpegPath.isEmpty ? null : ffmpegPath,
    ffprobe: ffprobePath.isEmpty ? null : ffprobePath,
  );
  bot.maxFileBytes = sendMaxBytes;
  log(
    'Hermes timeout ${askTimeout.inSeconds} s, Jay hub reconnects after '
    '${hubTimeout.inSeconds} s of silence.',
  );

  for (final old in ['PEER_REPLY_LIMIT', 'PEER_REPLY_WINDOW_MINUTES']) {
    if ((env[old] ?? '').trim().isNotEmpty) {
      log(
        '$old is no longer used: limits come from the group setting '
        '"Bot conversation"; PEER_MAX_TURNS_CAP is the operator ceiling.',
      );
    }
  }

  MediaProcessor? media;
  Timer? mediaCleanup;
  if (mediaOn) {
    media = MediaProcessor(
      settings: mediaSettings,
      transcribe: transcriber?.call,
      log: log,
    );
    final processor = media;
    Future<void> clean() async {
      final removed = await processor.cleanup();
      if (removed > 0) log('Media cleanup: removed $removed old item(s).');
    }

    await clean();
    mediaCleanup = Timer.periodic(const Duration(hours: 6), (_) => clean());
    log(
      'Media: files in ${mediaSettings.dir} '
      '(${mediaSettings.retention.inDays} days, '
      'max ${formatMediaSize(mediaSettings.maxFileBytes)}), voice '
      '${transcriber == null ? 'NOT transcribed (no ELEVENLABS_API_KEY)' : 'transcribed (${transcriber.model}, key from $sttKeyName)'}, '
      'images ${mediaSettings.imageInput ? 'as image input' : 'as files'}.',
    );
  } else {
    log('MEDIA_MODE=off: received files reach Hermes as fallback text only.');
  }

  OutgoingMedia? outgoing;
  if (sendOn) {
    outgoing = OutgoingMedia(
      roots: FileRoots(sendRoots.toList(), maxBytes: sendMaxBytes),
      ttsDir: '${mediaSettings.dir}/tts',
      speak: tts?.call,
      voiceMode: voiceMode,
      voiceWithText: voiceWithText,
      ttsMaxChars: ttsMaxChars,
      log: log,
    );
    final ffmpegOk = await bot.mediaTools.available;
    log(
      'Sending files: from ${sendRoots.length} root(s) '
      '(max ${formatMediaSize(sendMaxBytes)}), ffmpeg '
      '${ffmpegOk ? 'found (voice as AAC .m4a)' : 'NOT found (voice sent as MP3)'}, '
      'voice replies ${tts == null ? 'off (no ELEVENLABS_VOICE_ID or key)' : '${voiceMode.name} (${tts.model}, key from $ttsKeyName)'}.',
    );
  } else {
    log('MEDIA_SEND=off: replies are text only.');
  }

  // Forms (spec 2026-12-08-bot-forms): secrets typed into a form live in
  // their own encrypted file next to the bot store; Hermes sees names only.
  HermesForms? forms;
  if (flag('FORMS', fallback: true)) {
    final language = (env['FORM_LANGUAGE'] ?? 'en').trim().toLowerCase();
    try {
      forms = HermesForms(
        // Unisolated: Hermes could read the secrets file and its key, so
        // forms carry no secret fields at all (spec 2.0).
        secrets: isolation.allowsSecrets
            ? await BotSecrets.open(
                '${required('BOT_STORE_PATH')}.secrets',
                EncryptedFileStore.parseKey(
                  storeKeyText.isEmpty ? null : storeKeyText,
                ),
              )
            : null,
        language: language == 'cs' ? 'cs' : 'en',
      );
    } on StateError catch (e) {
      stderr.writeln(e.message);
      exit(78); // EX_CONFIG
    }
  }
  // A Hermes session the client had to create (first use, or lost by
  // Hermes) hears the conversation's canvas and topic again (AC-F15).
  HermesBridge? running;
  hermes.onSessionCreated = (key) async => running?.freshSessionPreamble(key);
  // Support bot (README "Bug reports from Jay users"): report files of
  // ANY Jay user are stored in this directory; they never reach Hermes.
  final reportDir = env['REPORT_INTAKE_DIR']?.trim() ?? '';
  var inbound = env[botInboundEnv];
  if (reportDir.isNotEmpty) {
    bot.onBugReports(BugReportIntake(directory: reportDir, log: log));
    // The server drops strangers' 1:1 messages under `owners`: no report
    // would arrive. The bridge still answers only its owners.
    if ((inbound ?? '').trim().toLowerCase() != 'open') {
      log('REPORT_INTAKE_DIR is set: $botInboundEnv is treated as "open".');
      inbound = 'open';
    }
    log('Bug report intake: on, files in $reportDir.');
  }
  final HermesBridge bridge;
  try {
    bridge = await runBridge(
      bot,
      delegationSettings: env,
      forms: forms,
      deleteSession: hermes.deleteSession,
      allowedHandles: parseAllowedHandles(env['ALLOWED_HANDLES']),
      peerHandles: parseAllowedHandles(env['PEER_BOT_HANDLES']),
      inbound: inbound,
      peerTurnsCap: peerTurnsCap,
      stream: hermes.chat,
      approve: hermes.approve,
      progress: progress,
      reactions: reactionMode,
      media: media,
      multimodal: (text, images, {required conversationId}) =>
          hermes.chat(text, conversationId: conversationId, images: images),
      outgoing: outgoing,
      ackReactions: ackReactions,
      runs: hermes,
      steer: steer,
      // An operator `stop` in BOT_COMMANDS goes to Hermes as before.
      busy: BusyPolicy(stopCommand: !definesStop(commands)),
      log: log,
    );
  } on DelegationConfigException catch (e) {
    stderr.writeln(e.message);
    await bot.close();
    exit(e.exitCode);
  }
  running = bridge;
  // AGENT_TOOLS (arch-agent-api.md 2.1): only with isolation verified on a
  // verified platform (Hermes under its own OS user on Linux); /rpc then
  // takes run tokens on the loopback port.
  final agentTools = HermesAgentTools.start(
    env: env,
    decision: isolation.decision,
    bot: bot,
    apiUrl: required('CALLTYPE_API_URL'),
    stateDir: storeLayout.stateDir,
    port: sendPort,
    os: Platform.isMacOS ? 'macos' : (Platform.isWindows ? 'windows' : 'linux'),
    hermesMacosVerified: hermesMacosBridgeUserVerified,
    log: log,
  );
  bridge.agentTools = agentTools;
  // Models, efforts, the steering level, /stop and the data note for the
  // app (2.2); an old server answers 404: logged, ignored.
  if (await bot.setRunOptions(
    hermesRunOptions(
      steer: steer,
      models: runModels,
      efforts: runEfforts,
      data: dataNote,
    ),
  )) {
    log(
      'Published run options (steer ${steer.name}, ${runModels.length} '
      'model(s), ${runEfforts.length} effort(s)'
      '${dataNote == null ? '' : ', data note ${dataNote.processing.name}/${dataNote.retention.name}'}).',
    );
  }
  log(
    'Connected. Waiting for messages (reactions: ${reactionMode.name}, '
    'acknowledgement reactions: ${ackReactions ? 'on' : 'off'}).',
  );
  final menu = withStopCommand(commands);
  if (menu.isNotEmpty) {
    try {
      await bot.setCommands(menu);
      log('Published ${menu.length} bot command(s).');
    } catch (error) {
      // An older server has no bot-commands endpoint: the "/" menu is a
      // convenience, the bot works without it.
      log('Could not publish BOT_COMMANDS: $error');
    }
  }

  final HttpServer? endpoint;
  try {
    endpoint = await startSendEndpoint(
      key: sendKey,
      port: sendPort,
      send: bridge.sendFromLocal,
      sendMedia: bridge.sendMediaFromLocal,
      react: bridge.reactFromLocal,
      rpc: agentTools?.handleRpc,
      log: log,
    );
  } on SocketException catch (error) {
    stderr.writeln('Cannot listen on 127.0.0.1:$sendPort: $error');
    exit(78); // EX_CONFIG
  }
  if (endpoint == null) {
    log('BRIDGE_SEND_KEY not set: local /send and /react are off.');
  }

  // Let `docker stop` flush the DB instead of killing mid-write.
  Future<void> shutdown(ProcessSignal _) async {
    log('Shutting down.');
    await endpoint?.close(force: true);
    await agentTools?.close();
    mediaCleanup?.cancel();
    await bot.close();
    hermes.close();
    transcriber?.close();
    tts?.close();
    exit(0);
  }

  ProcessSignal.sigint.watch().listen(shutdown);
  if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen(shutdown);
}

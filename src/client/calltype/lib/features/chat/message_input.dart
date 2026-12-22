import '../sharing/binary_paste.dart';
import '../../shared/widgets/avatar.dart';
import 'dart:async';

import 'package:calltype_core/messaging/run_options.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n.dart';
import '../../shared/widgets/bot_badge.dart';
import '../media/voice_composer.dart';
import 'bot_commands.dart';
import 'bot_run_widgets.dart';
import 'bot_runs.dart';
import 'mentions.dart';

/// Composable message input bar with text field and send button.
///
/// Sits at the bottom of the chat screen. Calls [onSend] with the
/// trimmed text when the user taps send (or presses Enter where
/// [enterSends]), then clears the field. The field grows to
/// [maxComposerLines] lines and scrolls inside after that.
///
/// Owns its own [TextEditingController] and disposes it properly to
/// avoid memory leaks — this is important because the input bar lives
/// as long as the chat screen and the controller holds native resources.
class MessageInput extends StatefulWidget {
  const MessageInput({
    super.key,
    required this.onSend,
    this.onAttachment,
    this.shareConversation,
    this.mentionCandidates = const [],
    this.replyAuthor,
    this.replyText,
    this.onCancelReply,
    this.onSendWithMentions,
    this.commandSuggestions,
    this.initialText,
    this.autofocus = false,
    this.loadDraft,
    this.saveDraft,
    this.loadDraftMentions,
    this.saveDraftMentions,
    this.enterSends,
    this.onVoice,
    this.runBots = const [],
    this.group = false,
    this.replySenderId,
    this.loadBotMenu,
    this.botBusyOf,
    this.onSendRun,
  });

  /// Desktop gestures are enabled only in writable conversations.
  final String? shareConversation;

  /// Lines the field grows to before it scrolls inside.
  static const maxComposerLines = 6;

  /// Whether a hardware Enter sends (Shift+Enter = new line), the default
  /// on web and desktop. On iOS / Android Enter inserts a new line and the
  /// send button sends, as in other messengers. Injected by tests; null =
  /// decided by the platform.
  final bool? enterSends;

  /// Reads the stored unsent text of this conversation; used only when
  /// [initialText] is empty (an explicit pre-fill wins).
  final Future<String?> Function()? loadDraft;

  /// Persists the current text (debounced, flushed when the app goes to the
  /// background, on dispose and right after a send). Blank = remove.
  final Future<void> Function(String text)? saveDraft;
  final Future<List<PickedMention>> Function()? loadDraftMentions;
  final Future<void> Function(List<PickedMention>)? saveDraftMentions;
  final VoidCallback? onAttachment;

  /// Sends a recorded voice message. When set, the mic replaces the send
  /// button while the field is empty (hold to record, contract 4.2).
  final Future<void> Function(VoiceClip clip)? onVoice;

  /// Used instead of [onSend] when set: also gets the identity ids of the
  /// picked @mentions still present in the text (contract section 8).
  final Future<void> Function(String text, List<String> mentions)?
  onSendWithMentions;

  final List<CommandBot> runBots;
  final bool group;
  final String? replySenderId;
  final Future<BotMenu> Function(String botId)? loadBotMenu;
  final BotBusyState Function(String botId)? botBusyOf;
  final Future<void> Function(String text, List<String> mentions, RunRequest? run)?
  onSendRun;

  /// Loads the "/" menu; null when the chat has no bot (no menu at all).
  /// Called each time a `/` starts the text, the caller caches.
  final Future<List<CommandSuggestion>> Function()? commandSuggestions;

  /// Pre-filled, NOT sent (bot deep link `/start <payload>`): the user
  /// reviews it and presses send.
  final String? initialText;
  final bool autofocus;

  /// Reply bar above the field; shown while [replyText] is non-null.
  final String? replyAuthor;
  final String? replyText;
  final VoidCallback? onCancelReply;

  /// Group members offered while the user types `@...`; empty in direct chats.
  final List<MentionCandidate> mentionCandidates;

  /// Called with the non-empty trimmed message text when the user submits.
  final Future<void> Function(String) onSend;

  @override
  State<MessageInput> createState() => _MessageInputState();
}

class _MessageInputState extends State<MessageInput>
    with WidgetsBindingObserver {
  final _controller = TextEditingController();
  late final _focus = FocusNode(onKeyEvent: _onKey);

  Timer? _draftTimer;
  CommandBot? _runBot;
  Future<BotMenu>? _menuLoad;
  BotRunOptions? _runOptions;
  String? _model;
  String? _effort;
  RunMode? _mode;
  String? _explicitBot;

  List<CommandBot> _addressedBots(String text) {
    if (!widget.group) return widget.runBots;
    final mentions = _mentionsFor(text);
    final commandTarget = _slashTarget(text);
    return [
      for (final bot in widget.runBots)
        if (mentions.contains(bot.deviceId) ||
            (commandTarget == null && widget.replySenderId == bot.deviceId))
          bot,
    ];
  }

  String? _slashTarget(String text) =>
      RegExp(r'^/[a-z0-9_]+@([a-z0-9-]+)(?=\s|$)')
          .firstMatch(text.toLowerCase())
          ?.group(1);

  List<String> _mentionsFor(String text) {
    if (!widget.group) return mentionedIds(text, _picked);
    final slashTarget = _slashTarget(text);
    // Resolve typed and restored bot mentions as well as inserted suggestions.
    // The group roster supplies the bot's wire-facing name and handle. A
    // picked suggestion wins over a bot's name (see composerMentionIds).
    return {
      ...composerMentionIds(
        text,
        picked: _picked,
        members: widget.mentionCandidates,
        bots: [
          for (final bot in widget.runBots)
            (id: bot.deviceId, name: bot.name, handle: bot.handle),
        ],
      ),
      if (slashTarget != null)
        for (final bot in widget.runBots)
          if (bot.handle?.toLowerCase() == slashTarget) bot.deviceId,
    }.toList();
  }

  void _syncRunBot() {
    final addressed = _addressedBots(_controller.text.trim());
    CommandBot? target;
    if (addressed.length <= 1) {
      _explicitBot = null;
      target = addressed.firstOrNull;
    } else {
      for (final bot in addressed) {
        if (bot.deviceId == _explicitBot) target = bot;
      }
    }
    if (target?.deviceId == _runBot?.deviceId) return;
    _runBot = target;
    _explicitBot = addressed.length > 1 ? target?.deviceId : null;
    _model = null;
    _effort = null;
    _mode = null;
    _runOptions = null;
    final load = widget.loadBotMenu;
    final future = _menuLoad = target == null || load == null
        ? null
        : load(target.deviceId);
    future?.then((menu) {
      if (mounted && identical(future, _menuLoad)) {
        setState(() => _runOptions = menu.run);
      }
    }, onError: (Object _) {});
  }

  BotBusyState _busyOf(String bot) =>
      widget.botBusyOf?.call(bot) ?? BotBusyState.idle;

  String _sendLabel(AppLocalizations l) {
    final bot = _runBot;
    if (bot == null || !_hasText || isBotStopCommand(_controller.text.trim())) {
      return l.chatInputSend;
    }
    final busy = _busyOf(bot.deviceId);
    if (!busy.busy || (_runOptions == null && busy.runId == null)) {
      return l.chatInputSend;
    }
    return runModeLabel(l, _mode ?? RunMode.steer);
  }

  Future<void> _pickOverride({
    required CommandBot bot,
    required bool model,
    required Map<String, String> choices,
  }) async {
    final l = context.l10n;
    final value = await pickRunOption(
      context,
      title: model ? l.botRunModel : l.botRunEffort,
      subtitle: l.botRunOnce,
      choices: choices,
      selected: model ? _model : _effort,
      defaultLabel: model ? l.botRunDefault : l.botRunAuto,
    );
    if (!mounted || value == null || _runBot?.deviceId != bot.deviceId) return;
    setState(() {
      if (model) {
        _model = value.isEmpty ? null : value;
      } else {
        _effort = value.isEmpty ? null : value;
      }
    });
  }

  Widget? _runControls(BuildContext context) {
    if (widget.onSendRun == null || isBotStopCommand(_controller.text.trim())) {
      return null;
    }
    final l = context.l10n;
    final addressed = _addressedBots(_controller.text.trim());
    final bot = _runBot;
    final controls = <Widget>[
      if (addressed.length > 1)
        TextButton(
          onPressed: _sending ? null : () async {
            final picked = await pickRunOption(
              context,
              title: l.botRunTarget,
              choices: {for (final bot in addressed) bot.deviceId: botRunName(bot)},
              selected: bot?.deviceId,
            );
            if (!mounted || picked == null) return;
            setState(() {
              _explicitBot = picked;
              _syncRunBot();
            });
          },
          child: Text(bot == null ? l.botRunTarget : botRunName(bot)),
        ),
    ];
    if (bot != null) {
      final busy = _busyOf(bot.deviceId);
      final models = runModels(_runOptions, busy);
      final efforts = runEfforts(_runOptions, busy);
      if (models.isNotEmpty || _model != null) {
        controls.add(TextButton(
          onPressed: _sending ? null : () => _pickOverride(bot: bot, model: true, choices: models),
          child: Text(l.botRunNamed(l.botRunModel, models[_model] ?? _model ?? l.botRunDefault)),
        ));
      }
      if (efforts.isNotEmpty || _effort != null) {
        controls.add(TextButton(
          onPressed: _sending ? null : () => _pickOverride(
            bot: bot,
            model: false,
            choices: {for (final effort in efforts) effort: effort},
          ),
          child: Text(l.botRunNamed(l.botRunEffort, _effort ?? l.botRunAuto)),
        ));
      }
      if (busy.busy && (_runOptions != null || busy.runId != null)) {
        controls.add(TextButton(
          onPressed: _sending ? null : () async {
            final selected = await pickRunOption(
              context,
              title: l.botRunMode,
              subtitle: runModeHint(l, busy, _runOptions),
              choices: {for (final mode in RunMode.values) mode.name: runModeLabel(l, mode)},
              selected: (_mode ?? RunMode.steer).name,
            );
            if (!mounted || selected == null || _runBot?.deviceId != bot.deviceId) return;
            setState(() => _mode = RunMode.fromWire(selected));
          },
          child: Text(runModeLabel(l, _mode ?? RunMode.steer)),
        ));
      }
    }
    if (controls.isEmpty) return null;
    return Wrap(alignment: WrapAlignment.start, spacing: 4, children: controls);
  }

  /// The text last handed to [MessageInput.saveDraft] (or loaded): an
  /// untouched composer never writes.
  String _savedDraft = '';
  List<PickedMention> _savedPicks = const [];
  static const _draftDelay = Duration(milliseconds: 400);

  bool get _enterSends =>
      widget.enterSends ??
      (kIsWeb ||
          switch (defaultTargetPlatform) {
            TargetPlatform.android ||
            TargetPlatform.iOS ||
            TargetPlatform.fuchsia => false,
            TargetPlatform.linux ||
            TargetPlatform.macOS ||
            TargetPlatform.windows => true,
          });

  /// Suggestions currently shown above the field. Kept as state (instead of
  /// recomputed in build) so setState runs only when the visible list changes.
  MentionQuery? _mention;
  List<MentionCandidate> _suggestions = const [];

  // Keep the location of each pick while editing. Matching only by label
  // can transfer a deleted pick to another person with the same label.
  String _previousText = '';
  final _positions = <int, PickedMention>{};
  List<PickedMention> get _picked {
    final offsets = _positions.keys.toList()..sort();
    return [for (final at in offsets) _positions[at]!];
  }

  void _trackEdit(String text, int caret) {
    final old = _previousText;
    _previousText = text;
    if (old == text || _positions.isEmpty) return;

    // The caret disambiguates edits such as deleting the first of two
    // adjacent identical mentions. Only trust it if the suffix agrees.
    final delta = text.length - old.length;
    final suffixMatches =
        caret >= 0 && caret >= delta && old.endsWith(text.substring(caret));
    final limit = suffixMatches ? caret : text.length;
    var start = 0;
    while (start < limit && start < old.length && old[start] == text[start]) {
      start++;
    }
    var end = old.length;
    while (end > start &&
        end + delta > start &&
        old[end - 1] == text[end + delta - 1]) {
      end--;
    }
    final before = Map.of(_positions);
    _positions.clear();
    for (final entry in before.entries) {
      final at = entry.key;
      final pick = entry.value;
      if (at + 1 + pick.token.length <= start) {
        _positions[at] = pick;
      } else if (at >= end) {
        _positions[at + delta] = pick;
      }
    }
    // Adding a letter at the edge changes the token even though all its
    // old characters survived. Never transfer that pick to a typed copy.
    _positions.removeWhere((at, pick) => !_matches(text, at, pick.token));
  }

  static final _tokenTail = RegExp(r'[\p{L}\p{N}_-]', unicode: true);

  bool _matches(String text, int at, String token) {
    final end = at + 1 + token.length;
    return (at == 0 || text[at - 1].trim().isEmpty) &&
        text.startsWith(token, at + 1) &&
        _tokenTail.matchAsPrefix(text, end) == null;
  }

  void _restorePicks(String draft, List<PickedMention> picks) {
    _previousText = draft;
    if (picks.isEmpty) return;
    // Draft rows have labels and ids only. Bind them in text order, with
    // the longest label first so @Echo Smith cannot consume an Echo pick.
    final labels = picks.map((p) => p.token).toSet().toList()
      ..sort((a, b) => b.length.compareTo(a.length));
    final places = <String, List<int>>{};
    for (
      var at = draft.indexOf('@');
      at >= 0;
      at = draft.indexOf('@', at + 1)
    ) {
      for (final label in labels) {
        if (!_matches(draft, at, label)) continue;
        (places[label] ??= []).add(at);
        at += label.length;
        break;
      }
    }
    // Older drafts may have more picks than occurrences. Keep the latest.
    for (final pick in picks.reversed) {
      final offsets = places[pick.token];
      if (offsets == null || offsets.isEmpty) continue;
      _positions[offsets.removeLast()] = pick;
    }
  }

  /// The "/" menu: [_commands] is the loaded list for the current `/` word
  /// (null = not loaded), [_commandQuery] what is typed after the slash.
  List<CommandSuggestion>? _commands;
  String? _commandQuery;
  List<CommandSuggestion> _commandMatches = const [];
  int _commandLoad = 0;

  /// Track whether the text field has content so we can conditionally
  /// enable the send button — prevents sending empty messages.
  bool _hasText = false;
  bool _sending = false;

  /// Hold-to-record state; null when the chat does not take voice.
  VoiceRecordController? _voice;

  VoiceRecordController _createVoice() => VoiceRecordController(
    onRecorded: (clip) async {
      final send = widget.onVoice;
      if (send == null) return;
      try {
        await send(clip);
      } catch (_) {
        if (mounted) _snack(context.l10n.chatAttachmentFailed);
      }
    },
    onOutcome: (outcome) {
      if (!mounted) return;
      final l10n = context.l10n;
      switch (outcome) {
        case VoiceOutcome.tooShort:
          _snack(l10n.voiceHoldToRecord);
        case VoiceOutcome.denied:
          _snack(l10n.voiceMicrophoneDenied);
        case VoiceOutcome.failed:
          _snack(l10n.voiceRecordFailed);
        case VoiceOutcome.cancelled:
          break;
      }
    },
  );

  void _snack(String text) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  void didUpdateWidget(MessageInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A roster update can arrive while a query is already open.
    final text = _controller.text;
    final cursor = _controller.selection.baseOffset;
    _mention = activeMentionQuery(text, cursor);
    _suggestions = _mention == null
        ? const []
        : filterMentions(widget.mentionCandidates, _mention!.query);
    if (!listEquals(
      [for (final bot in oldWidget.runBots) bot.deviceId],
      [for (final bot in widget.runBots) bot.deviceId],
    )) {
      _commands = null;
      _commandMatches = const [];
      _updateCommands(text, cursor);
    }
    _syncRunBot();
    // Choosing "Reply" means "I want to type now": put the cursor in the
    // field so the user does not have to click or tap it first.
    if (widget.replyText != null && oldWidget.replyText == null) {
      _focus.requestFocus();
    }
  }

  @override
  void initState() {
    super.initState();
    final initial = widget.initialText;
    if (initial != null && initial.isNotEmpty) {
      _controller.value = TextEditingValue(
        text: initial,
        selection: TextSelection.collapsed(offset: initial.length),
      );
      _hasText = initial.trim().isNotEmpty;
      // What the user now sees replaces an older stored draft.
      _flushDraft();
    } else {
      _restoreDraft();
    }
    _syncRunBot();
    _controller.addListener(_onTextChanged);
    WidgetsBinding.instance.addObserver(this);
    if (widget.onVoice != null) _voice = _createVoice();
  }

  Future<void> _restoreDraft() async {
    final load = widget.loadDraft;
    if (load == null) return;
    String? draft;
    List<PickedMention> picks;
    try {
      (draft, picks) = await (
        load(),
        widget.loadDraftMentions?.call() ??
            Future.value(const <PickedMention>[]),
      ).wait;
    } catch (_) {
      return;
    }
    // Typing that started before the load finished wins over the old draft.
    if (!mounted || draft == null || _controller.text.isNotEmpty) return;
    // Setting the text immediately resolves the addressed bot.
    _savedPicks = picks;
    _restorePicks(draft, picks);
    _savedDraft = draft;
    _controller.value = TextEditingValue(
      text: draft,
      selection: TextSelection.collapsed(offset: draft.length),
    );
  }

  void _scheduleDraft() {
    if (widget.saveDraft == null) return;
    _draftTimer?.cancel();
    _draftTimer = Timer(_draftDelay, _flushDraft);
  }

  void _flushDraft() {
    _draftTimer?.cancel();
    _draftTimer = null;
    final save = widget.saveDraft;
    final text = _controller.text;
    if (save == null) return;
    final picks = _picked;
    if (text == _savedDraft && listEquals(picks, _savedPicks)) return;
    _savedPicks = picks;
    _savedDraft = text;
    unawaited(save(text).catchError((Object _) {}));
    // A blank draft already deletes both rows in saveDraft.
    final savePicks = widget.saveDraftMentions;
    if (savePicks != null && text.trim().isNotEmpty) {
      unawaited(savePicks(picks).catchError((Object _) {}));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The OS may kill a backgrounded app without another callback.
    if (state != AppLifecycleState.resumed) _flushDraft();
  }

  /// Web / desktop: Enter sends, Shift+Enter falls through to the text
  /// input, which inserts the new line. Not while an IME is composing:
  /// there Enter commits the composition.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!_enterSends || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.enter &&
        key != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    if (HardwareKeyboard.instance.isShiftPressed ||
        _controller.value.composing.isValid) {
      return KeyEventResult.ignored;
    }
    unawaited(_submit());
    return KeyEventResult.handled;
  }

  /// Opens / filters / closes the "/" menu for the current text.
  void _updateCommands(String text, int cursor) {
    final load = widget.commandSuggestions;
    final query = load == null ? null : activeCommandQuery(text, cursor);
    if (query == null) {
      if (_commandQuery != null || _commandMatches.isNotEmpty) {
        setState(() {
          _commandQuery = null;
          _commands = null;
          _commandMatches = const [];
        });
      }
      return;
    }
    final wasClosed = _commandQuery == null;
    _commandQuery = query;
    if (wasClosed || _commands == null) {
      // A new "/" word: (re)load. The token guards against a slow answer
      // for an earlier "/" landing after the user moved on.
      final token = ++_commandLoad;
      load!().then((commands) {
        if (!mounted || token != _commandLoad || _commandQuery == null) return;
        setState(() {
          _commands = commands;
          _commandMatches = filterCommands(commands, _commandQuery!);
        });
      }, onError: (Object _) {});
    }
    final commands = _commands;
    if (commands != null) {
      setState(() => _commandMatches = filterCommands(commands, query));
    }
  }

  void _pickCommand(CommandSuggestion command) {
    final cursor = _controller.selection.baseOffset;
    final text = _controller.text;
    final end = cursor < 0 || cursor > text.length ? text.length : cursor;
    final result = text.replaceRange(0, end, command.insert);
    _controller.value = TextEditingValue(
      text: result,
      selection: TextSelection.collapsed(offset: command.insert.length),
    );
    _focus.requestFocus();
  }

  void _onTextChanged() {
    _trackEdit(_controller.text, _controller.selection.extentOffset);
    if (_controller.text != _savedDraft || !listEquals(_picked, _savedPicks)) {
      _scheduleDraft();
    }
    final hasText = _controller.text.trim().isNotEmpty;
    final cursor = _controller.selection.baseOffset;
    final previousBot = _runBot?.deviceId;
    _syncRunBot();
    _updateCommands(_controller.text, cursor);
    final mention = activeMentionQuery(_controller.text, cursor);
    final suggestions = mention == null
        ? const <MentionCandidate>[]
        : filterMentions(widget.mentionCandidates, mention.query);
    final changed =
        suggestions.length != _suggestions.length ||
        !suggestions.indexed.every((e) => identical(e.$2, _suggestions[e.$1]));
    if (hasText != _hasText ||
        changed ||
        previousBot != _runBot?.deviceId ||
        (widget.group && widget.runBots.isNotEmpty)) {
      setState(() {
        _hasText = hasText;
        _mention = mention;
        _suggestions = suggestions;
      });
    }
  }

  void _pick(MentionCandidate candidate) {
    final mention = _mention;
    if (mention == null) return;
    final cursor = _controller.selection.baseOffset;
    final result = applyMention(
      _controller.text,
      mention,
      cursor,
      candidate.token,
    );
    final id = candidate.id;
    _trackEdit(result.text, result.cursor);
    if (id != null) {
      _positions[mention.start] = (token: candidate.token, id: id);
    }
    _controller.value = TextEditingValue(
      text: result.text,
      selection: TextSelection.collapsed(offset: result.cursor),
    );
    _focus.requestFocus();
  }

  Future<void> _submit() async {
    final text = _controller.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      final withMentions = widget.onSendWithMentions;
      final sendRun = widget.onSendRun;
      final bot = _runBot;
      if (sendRun != null) {
        final mentions = _mentionsFor(text);
        final busy = bot == null ? BotBusyState.idle : _busyOf(bot.deviceId);
        final stop = isBotStopCommand(text);
        final model = stop ? null : _model;
        final effort = stop ? null : _effort;
        final mode = !stop && busy.busy && (_runOptions != null || busy.runId != null)
            ? (_mode ?? RunMode.steer)
            : null;
        final run = bot == null ? null : RunRequest(
          bot: bot.deviceId,
          model: model,
          effort: effort,
          mode: mode,
          runId: stop || mode == RunMode.steer || mode == RunMode.interrupt
              ? busy.runId
              : null,
        );
        if (bot != null && (model != null || effort != null)) {
          final menu = await widget.loadBotMenu?.call(bot.deviceId);
          if (!mounted ||
              _controller.text.trim() != text ||
              _runBot?.deviceId != bot.deviceId) {
            return;
          }
          final current = _busyOf(bot.deviceId);
          setState(() => _runOptions = menu?.run);
          if ((model != null && !runModels(menu?.run, current).containsKey(model)) ||
              (effort != null && !runEfforts(menu?.run, current).contains(effort))) {
            _snack(context.l10n.botRunChooseAgain);
            return;
          }
        }
        await sendRun(text, mentions, run?.hasChoice == true ? run : null);
        if (mounted && _runBot?.deviceId == bot?.deviceId) {
          _model = null;
          _effort = null;
          _mode = null;
          _explicitBot = null;
          _syncRunBot();
        }
      } else if (withMentions != null) {
        await withMentions(text, _mentionsFor(text));
      } else {
        await widget.onSend(text);
      }
      if (mounted && _controller.text.trim() == text) {
        _controller.clear();
        // Sent: the stored draft goes now, not after the debounce.
        _flushDraft();
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.l10n.chatInputNotSaved)),
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  /// The field row. While a voice message is recorded the attach button and
  /// the text field give way to the recording bar; the mic button keeps its
  /// place (and its element) so the held pointer keeps being tracked.
  Widget _inputRow(BuildContext context, ColorScheme colorScheme) {
    final voice = _voice;
    final recording =
        voice != null && voice.state != VoiceRecordState.idle;
    final showMic = voice != null && !_hasText;
    return Row(
      // Side buttons stay at the bottom line while the field grows.
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (recording)
          const SizedBox(width: 8)
        else
          IconButton(
            icon: const Icon(Icons.attach_file_rounded),
            tooltip: context.l10n.chatInputAttach,
            onPressed: widget.onAttachment,
          ),

        Expanded(
          child: recording
              ? VoiceRecordingBar(controller: voice)
              : TextField(
                  controller: _controller,
                  focusNode: _focus,
                  autofocus: widget.autofocus,
                  minLines: 1,
                  maxLines: MessageInput.maxComposerLines,
                  keyboardType: TextInputType.multiline,
                  textInputAction: TextInputAction.newline,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(
                    hintText: context.l10n.chatInputHint,
                    filled: true,
                    fillColor: colorScheme.surfaceContainerHighest,
                    // Fully rounded ends give the input field the pill shape
                    // that's become standard in messaging app UIs.
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(24),
                      borderSide: BorderSide.none,
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 10,
                    ),
                  ),
                ),
        ),

        const SizedBox(width: 4),

        // Mic while the field is empty (voice messages), otherwise the send
        // button, visually distinct when text is present.
        if (showMic)
          VoiceRecordButton(controller: voice)
        else
          IconButton(
            icon: Icon(
              Icons.send_rounded,
              color: _hasText
                  ? colorScheme.primary
                  : colorScheme.onSurfaceVariant,
            ),
            tooltip: _sendLabel(context.l10n),
            onPressed: _hasText && !_sending ? _submit : null,
          ),
      ],
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _flushDraft();
    _voice?.dispose();
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  // One tap region with the text field: tapping send, attach or a
  // suggestion is not a "tap outside" that would drop the keyboard first.
  @override
  Widget build(BuildContext context) {
    final bar = TextFieldTapRegion(child: _buildBar(context));
    final id = widget.shareConversation;
    return id == null ? bar : BinaryPaste(focus: _focus, conversation: id, child: bar);
  }

  Widget _buildBar(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_commandMatches.isNotEmpty)
            Material(
              color: colorScheme.surfaceContainer,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 200),
                child: ListView.builder(
                  shrinkWrap: true,
                  // Scrolling the suggestions must keep the keyboard up.
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.manual,
                  itemCount: _commandMatches.length,
                  itemBuilder: (context, i) {
                    final c = _commandMatches[i];
                    return ListTile(
                      dense: true,
                      // A command is a protocol token, never translated.
                      title: Text('/${c.command}'),
                      subtitle: Text(
                        c.botName == null
                            ? c.description
                            : context.l10n.chatCommandFromBot(
                                c.description,
                                c.botName!,
                              ),
                      ),
                      onTap: () => _pickCommand(c),
                    );
                  },
                ),
              ),
            ),
          if (_suggestions.isNotEmpty)
            Material(
              color: colorScheme.surfaceContainer,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 200),
                child: ListView.builder(
                  shrinkWrap: true,
                  // Scrolling the suggestions must keep the keyboard up.
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.manual,
                  itemCount: _suggestions.length,
                  itemBuilder: (context, i) {
                    final c = _suggestions[i];
                    return ListTile(
                      dense: true,
                      leading: c.id == null ? null : UserAvatar(identityId: c.id!, name: c.label, radius: 16),
                      title: NameWithBotBadge(name: c.label, isBot: c.isBot),
                      subtitle: c.profileName == null && c.detail == null
                          ? null
                          : Text([?c.profileName, ?c.detail].join(' · ')),
                      onTap: () => _pick(c),
                    );
                  },
                ),
              ),
            ),
          if (widget.replyText != null)
            Container(
              margin: const EdgeInsets.fromLTRB(8, 8, 8, 0),
              padding: const EdgeInsetsDirectional.only(start: 10),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHighest,
                border: BorderDirectional(
                  start: BorderSide(color: colorScheme.primary, width: 3),
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (widget.replyAuthor != null)
                          Text(
                            widget.replyAuthor!,
                            style: Theme.of(context).textTheme.labelSmall
                                ?.copyWith(
                                  color: colorScheme.primary,
                                  fontWeight: FontWeight.bold,
                                ),
                          ),
                        Text(
                          widget.replyText!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded),
                    tooltip: context.l10n.chatReplyCancel,
                    onPressed: widget.onCancelReply,
                  ),
                ],
              ),
            ),
          ?_runControls(context),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            child: ListenableBuilder(
              listenable: _voice ?? const AlwaysStoppedAnimation(0),
              builder: (context, _) => _inputRow(context, colorScheme),
            ),
          ),
        ],
      ),
    );
  }
}

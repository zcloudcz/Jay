// The ONLY file of this package that touches the bot runtime (same split
// as a2a_bridge): everything else is unit-tested without a hub.
import 'package:calltype_bot/calltype_bot.dart';

import 'package:jay_agent/jay_agent.dart' show RunScope;

import 'access.dart';
import 'agent_tools.dart';
import 'bridge.dart';
import 'history_store.dart';
import 'images.dart';
import 'provider.dart';
import 'public_dm.dart';

/// [ChatSink] over one incoming Jay message: replies go back into the
/// conversation it came from (the runtime quotes it in groups).
class _MessageSink implements ChatSink {
  _MessageSink(this._message, this._language, [this._control]);
  final BotMessage _message;
  final String _language;
  final TurnControl? _control;

  @override
  Future<void> sendForm(FormRequest form) async {
    await _message.sendForm(form, language: _language);
  }

  /// The progress message carries the run's Stop button (3.4) and is no
  /// side effect of the run (a restart stays possible).
  @override
  Future<ProgressHandle> progress(String text) async => _SentProgress(
    await _message.reply(
      text,
      actions: _control?.progressButtons ?? const [],
      progress: true,
    ),
    _control,
  );

  @override
  Future<void> reply(String text) async {
    await _message.reply(text);
  }

  @override
  Future<void> replyFile(String path) async {
    await _message.replyFile(path);
  }
}

/// [ChatSink] over an accepted form answer: the model's reply to it goes
/// into the conversation the form was posted in.
class _FormSink implements ChatSink {
  _FormSink(this._response, this._language);
  final BotFormResponse _response;
  final String _language;

  @override
  Future<ProgressHandle> progress(String text) async =>
      // Progress like a message turn's: other bots wait for the close.
      _SentProgress(await _response.reply(text, progress: true));

  @override
  Future<void> reply(String text) async {
    await _response.reply(text);
  }

  @override
  Future<void> replyFile(String path) =>
      Future.error(UnsupportedError('no files in an answer to a form'));

  @override
  Future<void> sendForm(FormRequest form) async {
    await _response.sendForm(form, language: _language);
  }
}

/// [IncomingFile] over a runtime attachment: the download and decryption
/// stay in calltype_bot (the app's MediaCipher), errors are mapped.
IncomingFile incomingFileOf(BotAttachment a) => IncomingFile(
  name: a.name,
  mime: a.mime,
  size: a.size,
  isImage: a.kind == MediaKind.image || a.mime.startsWith('image/'),
  caption: a.caption,
  read: (maxBytes) async {
    try {
      return await a.readBytes(maxBytes: maxBytes);
    } on BotMediaExpired {
      throw const IncomingFileExpired();
    } on BotMediaTooLarge {
      throw const IncomingFileTooLarge();
    }
  },
);

class _SentProgress implements ClosableProgress {
  _SentProgress(this._sent, [this._control]);
  final BotSentMessage _sent;
  final TurnControl? _control;

  /// The last edit of a turn removes the Stop button (3.4).
  List<MessageButton>? get _actions =>
      (_control?.finishing ?? false) &&
          (_control?.progressButtons?.isNotEmpty ?? false)
      ? const []
      : null;

  /// A status: a partly streamed answer, "Done.", "(stopped)". WHY interim:
  /// another bot in the chat must not take half an answer (or a status) as
  /// a message for it; it acts on [close].
  @override
  Future<void> update(String text) =>
      _sent.edit(text, actions: _actions, interim: true);

  /// The answer itself.
  @override
  Future<void> close(String text) => _sent.edit(text, actions: _actions);

  @override
  Future<void> resend(String text) async {
    await _sent.sendInstead(text);
  }
}

/// Steering of one turn (arch-steering-model.md 3): registers the run with
/// the runtime and wires stop, steer and the Stop button into [control].
TurnControl beginTurn(BotMessage message, LlmProvider provider) {
  late final RunHandle run;
  Future<T> mutating<T>(String method, Future<T> Function() call) =>
      run.mutating(method, call);
  final control = TurnControl(
    mutating: mutating,
    sideEffectNote: () => switch (run.sideEffects) {
      BotRunSideEffects.unknown => RunTexts.ambiguous(
        run.ambiguousMethod ?? 'an action',
      ),
      BotRunSideEffects.some => RunTexts.sideEffects,
      BotRunSideEffects.none => null,
    },
  );
  run = message.beginRun(
    RunControl(
      support: steerSupportOf(provider),
      inject: (s) {
        // In groups the steered line is labelled with its speaker like a
        // turn (handle when the runtime knows it).
        final from = s.ref is BotMessage ? s.ref as BotMessage : null;
        final who = message.isGroup
            ? memberLabel(
                handle: from?.senderHandle,
                displayName: from?.senderDisplayName,
                id: s.senderId,
              )
            : null;
        return control.inject(steerTextOf(s), senderLabel: who);
      },
      cancel: () async =>
          control.cancel(restart: run.cancelReason == CancelReason.restart),
    ),
  );
  control.run = run;
  control.progressButtons = [
    MessageButton(id: '$runStopButtonPrefix${run.id}', label: 'Stop'),
  ];
  return control;
}

/// The per-message model and effort of [message] for the provider (3.5).
RunChoice? runChoiceOf(BotMessage message) =>
    message.runModel == null && message.runEffort == null
    ? null
    : RunChoice(model: message.runModel, effort: message.runEffort);

/// The line in front of the answer when the choice was ignored (3.5).
String? modelNoteOf(BotMessage message) => switch (message.modelChoiceIgnored) {
  final reason? => RunTexts.modelIgnored(reason),
  null => null,
};

/// Sends the one-time greeting (spec B4) to every owner that has not had
/// it yet, so the bot shows up in the owner's chat list without anyone
/// typing a handle. The marker is written only after a successful send: a
/// failed greeting is retried on the next start, a sent one never repeats.
Future<void> greetOwners({
  required Iterable<String> handles,
  required HistoryStore store,
  required Future<void> Function(String handle, String text) send,
  required String displayName,
  void Function(String) log = _noLog,
}) async {
  for (final handle in handles) {
    if (await store.greeted(handle)) continue;
    try {
      await send(handle, BridgeTexts.greeting(displayName));
      await store.markGreeted(handle);
      log('Greeting sent to $handle.');
    } catch (e) {
      log('Greeting to $handle failed ($e); will retry on the next start.');
    }
  }
}

void _noLog(String _) {}

/// Publishes the "/" menu and the server inbound policy, then starts
/// answering through [bridge].
///
/// [allowedIds]: owner device id (lower-case) -> handle, from
/// `resolveAllowedHandles`.
///
/// Who is answered (spec 2026-11-09-bot-access, see [LlmAccess]): owners
/// everywhere; with [groupReplies] `members` any human member of a group
/// that has an owner in it; other bots only in groups, under the group's
/// bot-talk setting with an owner as member, capped by [peerTurnsCap].
/// Everyone else is dropped by the runtime BEFORE decryption, unless
/// [publicDm] is set (spec 2026-11-27-bot-public-dm): then anyone is
/// answered in 1:1 within its limits; groups keep the rules above.
Future<void> runJayGlue(
  CallTypeBot bot, {
  required LlmBridge bridge,
  required Map<String, String> allowedIds,
  GroupReplies groupReplies = GroupReplies.members,
  int peerTurnsCap = 50,
  String? inbound,
  int imageMaxBytes = defaultImageMaxBytes,
  DateTime Function()? now,
  bool ackReactions = true,
  bool forms = true,
  String formLanguage = 'en',
  PublicDmLimiter? publicDm,
  NotAllowedNotices? notAllowedNotices,
  BotRunOptions? runOptions,
  BusyPolicy busy = const BusyPolicy(),
  RunTimings runTimings = const RunTimings(),
  LlmAgentTools? agentTools,
  required void Function(String) log,
}) async {
  try {
    await bot.setCommands([
      for (final c in botCommands)
        BotCommand(command: c.command, description: c.description),
    ]);
  } catch (e) {
    // The menu is a convenience; the bot works without it (old server).
    log('Publishing bot commands failed: $e');
  }
  // arch-steering-model.md 2.2: models, efforts, steering level and /stop
  // for the app's picker (an old server answers 404: logged, ignored).
  if (runOptions != null) await bot.setRunOptions(runOptions);
  // A3: the server keeps strangers and owner-less groups away too.
  await publishInboundPolicy(
    bot,
    owners: allowedIds.values,
    inbound: inbound,
    log: log,
  );

  final access = LlmAccess(
    owners: allowedIds,
    groupReplies: groupReplies,
    botTalk: BotTalkPolicy(
      selfDeviceId: bot.deviceId,
      ownerIds: allowedIds.keys.toSet(),
      turnsCap: peerTurnsCap,
      ownerRule: OwnerRule.member,
      now: now,
    ),
    publicDm: publicDm,
  );
  // arch-delegation.md 4.2: in mode `signed` only the root owner makes a
  // group one "with an owner" (bot talk, GROUP_REPLIES, served groups).
  final delegation = bot.delegation;
  bindBotTalkOwners(delegation, access.botTalk);
  final notices = notAllowedNotices ?? NotAllowedNotices(now: now);
  if (publicDm != null) {
    log(
      'Public 1:1: on (per stranger ${publicDm.rate}/h, all strangers '
      '${publicDm.daily}/24 h, per peer bot ${publicDm.botRate}/h; groups '
      'unchanged).',
    );
  }

  /// The turn's outcome becomes the final acknowledgement reaction.
  void settle(BotMessage message, TurnOutcome outcome) {
    if (outcome.failed) message.markFailed();
    if (outcome.reaction != null) message.finalReaction = outcome.reaction;
  }

  /// T3: a group message that starts no turn goes into the history as
  /// context, labelled with who wrote it. A file is named, never downloaded.
  Future<void> context(BotMessage message) async {
    final name = memberLabel(
      handle: message.senderHandle,
      displayName: message.senderDisplayName,
      id: message.senderId,
    );
    final attachment = message.attachment;
    final text = attachment == null
        ? message.agentText
        : [
            '[file: ${attachment.name}]',
            if (attachment.caption != null) attachment.caption!,
          ].join(' ');
    await bridge.addContext(
      // A thread's chatter is context of that thread only.
      conversationId: message.conversationKey,
      senderLabel: message.senderIsBot == true ? '$name (bot)' : name,
      text: text,
    );
  }

  /// AGENT_TOOLS (arch-agent-api.md 2.3): the turn runs with a run token of
  /// its initiator, unless it is an `ask` turn (never tools, epic F 3.3).
  Future<TurnOutcome> withTools(
    BotMessage message,
    TurnControl control,
    Future<TurnOutcome> Function() body,
  ) async {
    final tools = agentTools;
    if (tools == null || message.ask != null) return body();
    final scopes = await tools.service.backend.scopesOf(
      message.senderId,
      message.conversationKey,
    );
    return tools.inTurn(
      scope: RunScope(
        runId: control.run?.id ?? message.id,
        initiatorId: message.senderId,
        conversationKey: message.conversationKey,
        agent: scopes.contains(BotScope.agent),
        untrustedContext: untrustedTurn(
          isGroup: message.isGroup,
          context: message.context,
        ),
      ),
      handle: control.run,
      body: body,
    );
  }

  Future<void> handle(BotMessage message) async {
    // Events for the run tokens' `events.poll` (no history is kept).
    await agentTools?.record(message);
    GroupInfo? group;
    final groupId = message.groupId;
    if (groupId != null) {
      try {
        group = await bot.group(groupId);
      } catch (e) {
        log('Group $groupId unreadable, message dropped: $e');
        return;
      }
    }
    // Mode `signed`: the scopes of the signed list decide (arch-delegation
    // 4.2); mode `legacy` keeps the operator rules unchanged (AC-C5).
    final scopes = delegation.signed
        ? await delegation.scopesOf(
            message.senderId,
            groupId: groupId,
            senderIsBot:
                group?.member(message.senderId)?.isBot ??
                message.senderIsBot ??
                false,
            groupMembers: {...?group?.members.map((m) => m.deviceId)},
          )
        : null;
    // P8/P10: a stranger of a public bot needs its bot flag for the limits
    // and gets one log line (handle, never content).
    final stranger =
        groupId == null &&
        (scopes == null
            ? access.isPublicStranger(message.senderId)
            : scopes.publicOnly && access.publicDm != null);
    bool? directIsBot;
    var who = message.senderId;
    if (stranger || (scopes != null && groupId == null && !scopes.chat)) {
      final profile = await bot.peerProfile(message.senderId);
      directIsBot = profile?.isBot;
      who = profile?.handle ?? message.senderId;
    }
    final decision = scopes == null
        ? access.decide(message.senderId, group, directIsBot: directIsBot)
        : access.decideSigned(
            message.senderId,
            group,
            scopes,
            directIsBot: directIsBot,
          );
    if (stranger) {
      final kind = switch (directIsBot) {
        true => 'bot',
        false => 'human',
        null => 'unknown, treated as a bot',
      };
      final outcome = switch (decision) {
        Answer() => 'answered',
        PublicLimitNotice(:final daily) =>
          'limit notice (${daily ? 'daily cap' : 'hourly limit'})',
        Ignore(:final reason) => 'dropped: $reason',
        BotLimitNotice() || NotAllowed() => 'dropped',
      };
      log('Public 1:1: $who ($kind): $outcome');
    }
    switch (decision) {
      case NotAllowed():
        // No 👀 and no turn; the notice at most once per sender per hour,
        // never to a bot (an unknown 1:1 sender counts as a bot).
        final isBot = groupId == null
            ? directIsBot ?? true
            : group?.member(message.senderId)?.isBot ?? true;
        if (!isBot && notices.take(message.senderId)) {
          await message.reply(notAllowedNotice);
        }
        return;
      case PublicLimitNotice(:final daily):
        // No 👀: nothing was accepted, the model is not called.
        await message.reply(
          daily ? BridgeTexts.publicDailyLimit : BridgeTexts.publicSenderLimit,
        );
        return;
      case Ignore():
        // Not a turn (e.g. a bot the bot-talk rules refuse), but in a group
        // that reads along it is still context (spec 2026-11-13-group-topics
        // row 19).
        if (group != null &&
            group.botTalk.botsReadAll &&
            access.botTalk.hasOwner(group)) {
          await context(message);
        }
        return;
      case BotLimitNotice():
        // Unquoted on purpose (same as hermes_bridge): a quote addresses
        // the other bot, which would count the notice as one more turn.
        await bot.send(to: groupId!, text: BridgeTexts.botLimit);
        return;
      case Answer(:final label):
        // Spec A7: actions only for an owner's own 1:1 chat; groups and
        // peer bots never run them.
        // Mode `signed`: actions need the `actions` scope, secret forms the
        // `secrets` scope, both still 1:1 only (4.2, AC-C3).
        final actionsAllowed =
            groupId == null &&
            (scopes == null
                ? access.ownerHandle(message.senderId) != null
                : scopes.scopes.contains(BotScope.actions));
        final actionsAllowedForForms =
            groupId == null &&
            (scopes == null
                ? actionsAllowed
                : scopes.scopes.contains(BotScope.secrets));
        // `ask:` (arch-canvas-search-ask.md 3.3): only the question is the
        // user turn, the excerpt travels as a context item, and the turn is
        // read only (see [LlmBridge.handle]).
        final ask = message.ask;
        // Accepted: 👀 before the turn (spec 2026-11-11-bot-ack-reactions).
        // Ignored messages and the bot-limit notice above get nothing.
        await message.accept();
        // Steering (arch-steering-model.md 3): from here on a further
        // message for this key is steered, queued or refused by the
        // runtime, and `/stop` reaches this turn.
        final control = beginTurn(message, bridge.provider);
        final earlier = [for (final m in message.mergedMessages) m.agentText];
        // Files are looked at only now, after the access rules: nothing is
        // downloaded for a sender the bot would not answer (spec M4).
        final attachment = message.attachment;
        if (attachment == null) {
          settle(
            message,
            await withTools(
              message,
              control,
              () => bridge.handle(
                conversationId: message.conversationKey,
                // agentText: mentions as `@"Name" (handle)` (mentions spec 4).
                text: ask?.question ?? message.agentText,
                sink: _MessageSink(message, formLanguage, control),
                choice: runChoiceOf(message),
                control: control,
                earlier: earlier,
                note: modelNoteOf(message),
                senderLabel: label,
                actionsAllowed: actionsAllowed,
                imageGenerationAllowed: !stranger,
                context: message.context,
                thread: message.thread,
                ask: ask != null,
                // Spec 2026-12-08-bot-forms: questionnaires wherever the bot
                // answers (not to strangers of a public bot); a form that
                // asks for secrets only in an owner's own 1:1 chat, like the
                // actions that use them.
                formsAllowed: forms && !stranger,
                sensitiveFormsAllowed: forms && actionsAllowedForForms,
              ),
            ),
          );
          return;
        }
        switch (await readIncomingImage(
          incomingFileOf(attachment),
          maxBytes: imageMaxBytes,
          log: log,
        )) {
          case RefusedFile(:final reply):
            await message.reply(reply);
          case AcceptedImage(:final image):
            settle(
              message,
              await withTools(
                message,
                control,
                () => bridge.handle(
                  conversationId: message.conversationKey,
                  // The caption, never the media fallback body ("Image (12
                  // KB). Update Jay..."), which is for old clients.
                  text: attachment.caption ?? '',
                  sink: _MessageSink(message, formLanguage, control),
                  choice: runChoiceOf(message),
                  control: control,
                  earlier: earlier,
                  note: modelNoteOf(message),
                  senderLabel: label,
                  images: [image],
                  actionsAllowed: actionsAllowed,
                  imageGenerationAllowed: !stranger,
                  context: message.context,
                  thread: message.thread,
                  // An `ask` with an attachment stays read only: the bridge
                  // drops actions, image generation and forms for it.
                  ask: ask != null,
                  formsAllowed: forms && !stranger,
                  sensitiveFormsAllowed: forms && actionsAllowedForForms,
                ),
              ),
            );
        }
    }
  }

  /// An accepted answer to a form this bot sent (spec 2026-12-08-bot-forms):
  /// the same access rules as a message, then one model turn. Secret values
  /// never reach the model (see [LlmBridge.handleFormResponse]).
  Future<void> handleForm(BotFormResponse response) async {
    // Nobody is answered because of a form: the form itself came from a
    // turn the bot accepted, but the rules may have changed since.
    GroupInfo? group;
    final groupId = response.groupId;
    if (groupId != null) {
      try {
        group = await bot.group(groupId);
      } catch (e) {
        log('Group $groupId unreadable, form answer dropped: $e');
        return;
      }
    }
    final scopes = delegation.signed
        ? await delegation.scopesOf(
            response.senderId,
            groupId: groupId,
            senderIsBot: group?.member(response.senderId)?.isBot ?? false,
            groupMembers: {...?group?.members.map((m) => m.deviceId)},
          )
        : null;
    final decision = scopes == null
        ? access.decide(response.senderId, group)
        : access.decideSigned(response.senderId, group, scopes);
    if (decision is! Answer) {
      log('Form answer ${response.formId} from ${response.senderId} ignored.');
      return;
    }
    final owner =
        groupId == null &&
        (scopes == null
            ? access.ownerHandle(response.senderId) != null
            : scopes.scopes.contains(BotScope.actions));
    final secrets =
        groupId == null &&
        (scopes == null ? owner : scopes.scopes.contains(BotScope.secrets));
    await bridge.handleFormResponse(
      conversationId: response.conversationId,
      response: response,
      sink: _FormSink(response, formLanguage),
      senderLabel: decision.label,
      actionsAllowed: owner,
      formsAllowed: forms,
      sensitiveFormsAllowed: forms && secrets,
      groupTopic: groupId == null
          ? null
          : (await bot.groupTopic(groupId))?.topic,
    );
  }

  // Reactions: no handler is set, so the runtime acknowledges and ignores
  // them (spec B2). Also other bots' reactions to this bot's
  // acknowledgements: they never start a turn, so two bots cannot loop.
  // Before onMessage, which connects (queued messages arrive at once).
  bot.onContext(context);
  // Any human message in a group ends the bot talk exchange there, not only
  // one that addresses this bot (BotTalkPolicy class doc).
  bot.onHumanActivity((groupId, _) => access.botTalk.humanSpoke(groupId));
  // A thread key the runtime dropped (least recently used bound): its
  // history and summary go too, so the thread starts fresh next time.
  bot.onConversationKeyDropped((key) {
    bridge.history.reset(key).catchError((Object e) {
      log('Forgetting dropped key failed: ${e.runtimeType}');
    });
  });
  if (forms) bot.onFormResponse(handleForm);
  final tools = agentTools;
  if (tools != null) {
    // A confirmation request's Allow / Deny (arch-agent-api.md 2.3) must
    // not queue behind the turn that waits for it, so presses run outside
    // the queue while tools are on; other presses go to [handle] as before.
    bot.onAction((press) async {
      if (await tools.handlePress(press)) return;
      await handle(press);
    });
  }
  await bot.onMessage(
    handle,
    // The group rule of A4/A5: a group with an owner in it is one this bot
    // works for, so it reads its topic and (with botsReadAll) its context
    // from every member, also from senders it does not answer.
    servesGroup: (groupId) async =>
        access.botTalk.hasOwner(await bot.group(groupId)),
    // The app sends small photos inline (`type: file`), spec M4.
    receiveFiles: true,
    allowSender: access.allowSender,
    // P3: 1:1 only; group messages never reach this check.
    allowDirectSender: access.allowDirectSender,
    // WHY a group lookup before decryption: only for senders that are not
    // owners, cached per group and dropped on the server's group hints.
    allowGroupSender: (id, groupId) async =>
        access.admitGroupSender(await bot.group(groupId), id),
    // Manual: [LlmAccess] decides above, and only an answered message
    // gets 👀 then ✅ / 👍 / ❌ or the model's [react:EMOJI].
    ackReactions: ackReactions ? const AckReactions(manual: true) : null,
    // Steering, queue, /stop and the run state (arch-steering-model.md).
    busy: busy,
    runTimings: runTimings,
  );
}

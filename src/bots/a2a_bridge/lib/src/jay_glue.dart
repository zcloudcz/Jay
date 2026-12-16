// The ONLY file of this package that touches the bot runtime.
//
// It is written against the runtime API of contract section 5
// (docs/superpowers/specs/2026-11-05-agent-messaging-contract.md):
// `BotMessage.reply` returning `BotSentMessage`, `BotSentMessage.edit`,
// `CallTypeBot.setCommands` and calltype_core's `BotCommand`.
import 'package:a2a_bridge/a2a_bridge.dart';
import 'package:calltype_bot/calltype_bot.dart';

/// [ChatSink] over one incoming Jay message: replies go back into the
/// conversation it came from (the runtime quotes it in groups).
class _MessageSink implements ChatSink {
  _MessageSink(this._message, [this._stop = const []]);
  final BotMessage _message;

  /// The run's Stop button (arch-steering-model.md 3.4).
  final List<MessageButton> _stop;

  /// A status message, no side effect of the run (3.6).
  @override
  Future<ProgressHandle> progress(String text) async =>
      _SentProgress(await _message.reply(text, actions: _stop, progress: true));

  @override
  Future<void> reply(String text) async {
    await _message.reply(text);
  }
}

class _SentProgress implements ClosableProgress {
  _SentProgress(this._sent);
  final BotSentMessage _sent;

  @override
  // Interim: a status of the task, never the answer (other bots wait for
  // [close]).
  Future<void> update(String text) => _sent.edit(text, interim: true);

  /// The last edit removes the Stop button.
  @override
  Future<void> close(String text) => _sent.edit(text, actions: const []);

  @override
  Future<void> resend(String text) async {
    await _sent.sendInstead(text);
  }

  /// Interim: "(stopped)" is a status. As a final edit it would start a
  /// turn of the bot this progress message replied to.
  @override
  Future<void> stop(String text) =>
      _sent.edit(text, actions: const [], interim: true);
}

/// The `stop` entry of the "/" menu (3.4).
const _stopCommand = BotCommand(
  command: 'stop',
  description: 'Stop the current task (/stop all: also the queue)',
);

/// Publishes the agent's skills as the bot's "/" menu and starts answering
/// messages of the allowed owners through [bridge].
///
/// [allowedIds]: owner device id (lower-case) -> handle, from
/// `resolveAllowedHandles`.
///
/// WHY only owners, also in groups, and never other bots: the agent behind
/// the bridge may hold tools and data of its operator; contract D9 gives
/// this bot the same allowlist model as the Hermes bridge, minus bot talk
/// (an A2A agent answering other bots in a loop is exactly what nobody
/// watches). Other senders are dropped by the runtime BEFORE decryption.
Future<void> runJayGlue(
  CallTypeBot bot, {
  required A2aBridge bridge,
  required Map<String, String> allowedIds,
  bool ackReactions = true,
  BusyPolicy busy = const BusyPolicy(),
  RunTimings runTimings = const RunTimings(),
  BotRunDataNote? dataNote,
  required void Function(String) log,
}) async {
  // An agent skill named `stop` keeps its name; the runtime then leaves
  // `/stop` to the agent (BusyPolicy.stopCommand off).
  final agentStop = bridge.commands.any((c) => c.command == 'stop');
  try {
    await bot.setCommands([
      for (final c in bridge.commands)
        BotCommand(command: c.command, description: c.description),
      if (!agentStop) _stopCommand,
    ]);
  } catch (e) {
    // The menu is a convenience; the bot works without it (old server).
    log('Publishing bot commands failed: $e');
  }
  // arch-steering-model.md 2.2, 3.3, 3.5: an A2A agent takes no message
  // while it works (queue), can be stopped (CancelTask), has no models.
  // One options object with the data note: setRunOptions replaces the
  // whole published set, so a second call with only the note would drop
  // the queue mode and the Stop capability.
  if (await bot.setRunOptions(
        BotRunOptions(steer: SteerSupport.queue, stop: true, data: dataNote),
      ) &&
      dataNote != null) {
    log(
      'Published the data note (processing ${dataNote.processing.name}, '
      'retention ${dataNote.retention.name}).',
    );
  }

  // Group context (spec 2026-11-13-group-topics T3): what the group said
  // between two owner turns, in memory.
  final context = GroupContextBuffer();

  final delegation = bot.delegation;
  final notices = NotAllowedNotices();

  /// Mode `signed` (arch-delegation.md 4.2): a human with `chat` starts a
  /// turn; other bots never (contract D9 stays). Null = not allowed.
  Future<String?> signedLabel(BotMessage message) async {
    GroupInfo? group;
    if (message.groupId != null) {
      try {
        group = await bot.group(message.groupId!);
      } catch (_) {
        return null;
      }
    }
    final member = group?.member(message.senderId);
    final isBot =
        member?.isBot ??
        message.senderIsBot ??
        (await bot.peerProfile(message.senderId))?.isBot ??
        true;
    if (isBot) return null;
    final scopes = await delegation.scopesOf(
      message.senderId,
      groupId: message.groupId,
      groupMembers: {...?group?.members.map((m) => m.deviceId)},
    );
    if (!scopes.chat) {
      if (notices.take(message.senderId)) {
        await message.reply(notAllowedNotice);
      }
      return null;
    }
    return allowedIds[message.senderId.toLowerCase()] ??
        member?.handle ??
        // A profile name is free text of its owner: quoted in the header.
        (member?.displayName == null
            ? null
            : quotedProfileName(member!.displayName!)) ??
        (await bot.peerProfile(message.senderId))?.handle ??
        message.senderId;
  }

  Future<void> handle(BotMessage message) async {
    final owner = delegation.signed
        ? await signedLabel(message)
        : allowedIds[message.senderId.toLowerCase()];
    if (owner == null) return; // belt and braces; allowSender already said no
    // Accepted: 👀 now (manual mode, so a refused sender gets none).
    await message.accept();
    // Queue mode and stop (3.3): a further message waits for this turn,
    // `/stop` or the Stop button cancels the agent's task.
    final cancel = A2aTurnCancel(bridge.client, log: log);
    final run = message.beginRun(
      RunControl(
        support: SteerSupport.queue,
        cancel: cancel.cancel,
        detachWhen: () => cancel.detached,
      ),
    );
    final note = message.modelChoiceIgnored;
    final failed = await bridge.handle(
      // A thread has its own agent context and task (arch-threads.md 5).
      conversationId: message.conversationKey,
      // An `ask:` body goes as it is (question, separator, excerpt): the
      // agent keeps its context (arch-canvas-search-ask.md 3.3).
      // Mentions reach the agent as `@"Name" (handle)` (mentions spec 4).
      text: message.agentText,
      sink: _MessageSink(message, [
        MessageButton(id: '$runStopButtonPrefix${run.id}', label: 'Stop'),
      ]),
      cancel: cancel,
      // An A2A agent has no models: a chosen one is ignored with the note.
      note: note == null ? null : RunTexts.modelIgnored(note),
      // In a group several owners may talk to the same agent context.
      senderLabel: message.isGroup ? owner : null,
      groupTopic: message.groupTopic,
      groupTopicVersion: message.groupTopicVersion,
      context: message.context,
      groupContext: message.isGroup
          ? context.take(message.conversationKey)
          : null,
      ask: message.ask != null,
      // The send to the agent is a mutation of the run (3.6).
      mutating: run.mutating,
    );
    if (failed && run.acceptsOutput) message.markFailed();
  }

  // Before onMessage, which connects.
  bot.onContext((message) async => context.addMessage(message));
  // A thread key the runtime dropped (least recently used bound): its agent
  // context and open task are forgotten, the thread starts fresh.
  bot.onConversationKeyDropped((key) {
    bridge.state.reset(key).catchError((Object e) {
      log('Forgetting dropped key failed: $e');
    });
  });
  await bot.onMessage(
    handle,
    allowSender: (id) => allowedIds.containsKey(id.toLowerCase()),
    // The groups this bridge works for: an owner is a member. Only there
    // are other members' messages decrypted, for the topic and as context;
    // they never start a turn.
    servesGroup: (groupId) async {
      // Mode `legacy`: the allowlist exactly as before (AC-C5); mode
      // `signed`: the root owner only.
      final owners = delegation.signed
          ? delegation.policy.groupOwnerIds
          : allowedIds.keys.map((k) => k.toLowerCase()).toSet();
      return (await bot.group(
        groupId,
      )).members.any((m) => owners.contains(m.deviceId.toLowerCase()));
    },
    // Manual (spec 2026-11-11-bot-ack-reactions R4): [handle] accepts after
    // the access check, so every accepted message gets 👀 and then ✅ / 👍 /
    // ❌, and a sender the signed list refuses gets none (arch-delegation
    // 4.2). No model directive here: A2A agents do not know it. Reactions
    // get no handler, so they are acked and ignored (also other bots'
    // reactions: they never start a turn).
    ackReactions: ackReactions ? const AckReactions(manual: true) : null,
    busy: busy.enabled && agentStop
        ? BusyPolicy(maxQueued: busy.maxQueued, stopCommand: false)
        : busy,
    runTimings: runTimings,
  );
  // Mode `signed`: the relay projection of the list (this bridge publishes
  // no operator inbound policy, so only a signed list publishes one).
  if (delegation.signed) await delegation.resume();
}

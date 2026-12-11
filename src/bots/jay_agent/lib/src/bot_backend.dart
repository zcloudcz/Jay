// ---------------------------------------------------------------------------
// bot_backend.dart - the agent backend over the calltype_bot runtime
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2 and 3.1.
//
// Everything the daemon does for the bot identity goes through the same
// runtime a bridge uses (calltype_bot: E2E sends, groups, threads, polls,
// forms, media; calltype_core: spaces, canvases, search, ask), so an agent
// produces exactly the wire format the app produces.
//
// Receiving: whoever owns the runtime's handlers (the `jay run` daemon or a
// bridge, S26) feeds what arrives into [recordMessage], [recordReaction],
// [recordFormResponse], [recordAction], [recordSpaceChanged] and
// [recordMemberChanged]. They become events and, with history on, stored
// messages. The backend never sees what the handler did not pass in.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:calltype_bot/calltype_bot.dart';
import 'package:calltype_core/messaging/thread.dart' show ThreadEvent;
import 'package:calltype_core/search/ask_builder.dart';
import 'package:calltype_core/search/message_search.dart';
import 'package:calltype_core/search/search_query.dart';
import 'package:dio/dio.dart' show DioException;

import 'agent_service.dart'
    show AgentService, SearchDirectorySource, defaultAgentFileMaxBytes;
import 'backend.dart';
import 'errors.dart';
import 'history_store.dart';
import 'space_ops.dart';

class BotAgentBackend implements AgentBackend, SearchDirectorySource {
  BotAgentBackend({
    required this.bot,
    required this.apiUrl,
    SpaceOps? spaces,
    this.history,
    void Function(String line)? log,
  }) : spaces = spaces ?? ServiceSpaceOps(bot),
       log = log ?? ((_) {}) {
    // Wired here rather than by each host, so every daemon and bridge that
    // builds a backend gets the GroupChanged re-check (arch-agent-api.md
    // 2.3) without its own subscription.
    _groupSub = bot.groupChanges.listen(recordGroupChanged);
  }

  /// Operational log (never message text).
  final void Function(String line) log;

  final CallTypeBot bot;
  final String apiUrl;
  final SpaceOps spaces;

  /// Null = `AGENT_HISTORY=off`.
  final HistoryStore? history;

  final _events = StreamController<AgentEvent>.broadcast();
  final _groupChanges = StreamController<String>.broadcast();
  late final StreamSubscription<String> _groupSub;

  /// Messages this bot sent (id -> conversation), for edit / delete / react
  /// targets when history is off.
  final _sent = <String, String>{};
  final _business = <String, bool>{};

  @override
  String get selfId => bot.deviceId.toLowerCase();

  @override
  Stream<AgentEvent> get events => _events.stream;

  @override
  Stream<String> get groupChanges => _groupChanges.stream;

  // -- Lookups --------------------------------------------------------------

  @override
  Future<GroupView?> group(String groupId) async {
    final id = groupId.toLowerCase();
    // Fresh: the daemon caches for at most 60 s itself.
    bot.invalidateGroups(id);
    final info = await bot.groupOrNull(id);
    if (info == null) return null;
    final spaceId = await spaces.spaceOfGroup(id);
    String? visibility;
    if (spaceId != null) {
      visibility = (await spaces.view(spaceId))?.channels[id];
    }
    return GroupView(
      groupId: id,
      members: {for (final m in info.members) m.deviceId: m.role},
      spaceId: spaceId,
      visibility: visibility,
      business: _business[id] ?? false,
    );
  }

  @override
  Future<SpaceView?> space(String spaceId) => spaces.view(spaceId);

  @override
  Future<String?> identityOfHandle(String handle) async =>
      (await bot.deviceIdForHandle(handle.toUpperCase()))?.toLowerCase();

  @override
  Future<String?> conversationOfMessage(String messageId) async =>
      _sent[messageId] ?? (await history?.get(messageId))?.conversation;

  @override
  Future<bool> isContact(String identityId) async =>
      (await _contacts()).any((c) => c['deviceId'] == identityId.toLowerCase());

  @override
  Future<Set<BotScope>> scopesOf(
    String identityId,
    String conversationKey,
  ) async {
    final conv = conversationKey.split('#').first;
    final g = await group(conv);
    return (await bot.delegation.scopesOf(
      identityId.toLowerCase(),
      groupId: g?.groupId,
      groupMembers: g?.members.keys.toSet() ?? const {},
    )).scopes;
  }

  @override
  Future<SearchDirectory> searchDirectory() async {
    final h = history;
    final conversations = <SearchConversation>[];
    final people = <String, SearchPerson>{};
    if (h != null) {
      for (final id in await h.conversations()) {
        GroupView? g;
        try {
          g = await group(id);
        } catch (_) {
          g = null;
        }
        conversations.add(
          SearchConversation(
            id: id,
            isGroup: g != null,
            title: id,
            spaceId: g?.spaceId,
            business: g?.business ?? false,
          ),
        );
      }
      for (final p in await h.people()) {
        people[p.id] = p;
      }
    }
    return SearchDirectory(
      selfIdentityId: selfId,
      conversations: conversations,
      people: people.values.toList(),
      mentionTokens: [bot.handle, bot.displayName],
      selfName: bot.displayName,
    );
  }

  // -- Contacts (local, in the bot's bridge state) --------------------------

  static const _contactsKey = 'agent:contacts';

  Future<List<Map<String, Object?>>> _contacts() async {
    final raw = await bot.readBridgeState(_contactsKey);
    if (raw == null) return [];
    try {
      return [
        for (final c in jsonDecode(raw) as List)
          (c as Map).cast<String, Object?>(),
      ];
    } catch (_) {
      return [];
    }
  }

  Future<String> _identity(String handle) async =>
      await identityOfHandle(handle) ??
      (throw AgentException.notFound('unknown_handle'));

  // -- Receiving ------------------------------------------------------------

  Map<String, Object?> _sender(
    String id, {
    String? handle,
    String? name,
    bool isBot = false,
  }) => {
    'deviceId': id.toLowerCase(),
    'handle': handle,
    'displayName': name,
    'isBot': isBot,
  };

  Future<bool> _isBusiness(String? groupId) async {
    if (groupId == null) return false;
    final key = groupId.toLowerCase();
    final known = _business[key];
    if (known != null) return known;
    try {
      return _business[key] = await bot.isBusinessGroup(key);
    } catch (_) {
      // Unknown: treated as business, so nothing is kept (fail closed).
      return true;
    }
  }

  /// A message the handler received (or a context message).
  Future<void> recordMessage(BotMessage m) async {
    final attachment = m.attachment;
    final kind = m.poll != null
        ? 'poll'
        : attachment != null
        ? 'file'
        : 'text';
    final record = HistoryRecord(
      messageId: m.id,
      conversation: m.conversationId,
      senderId: m.senderId,
      createdAt: m.createdAt ?? DateTime.now(),
      kind: kind,
      type: m.poll != null
          ? 'poll'
          : attachment != null
          ? 'media'
          : 'text',
      text: m.poll != null ? m.poll!.question : (attachment?.caption ?? m.text),
      body: m.poll != null
          ? m.poll!.encode()
          : attachment == null
          ? null
          : jsonEncode({
              ...attachment.storable,
              'caption': ?attachment.caption,
            }),
      threadRoot: m.thread?.rootId,
      senderHandle: m.senderHandle,
      senderName: m.senderDisplayName,
      replyTo: m.replyTo?.id,
      mentions: m.mentions,
      file: attachment == null
          ? null
          : {
              'name': attachment.name,
              'size': attachment.size,
              'mime': attachment.mime,
            },
    );
    if (history != null) {
      await history!.add(
        record,
        messageType: attachment != null ? 'media' : 'text',
        ask: m.ask != null,
        business: await _isBusiness(m.groupId),
      );
    }
    _events.add(
      AgentEvent(
        type: 'message',
        conversation: m.conversationId,
        threadRoot: m.thread?.rootId,
        payload: {'message': AgentService.messageJson(record)},
      ),
    );
  }

  /// A thread event (start, rename, archive, reopen) in [groupId].
  void recordThreadEvent({
    required String groupId,
    required String rootId,
    required String event,
    String? title,
  }) => _events.add(
    AgentEvent(
      type: 'thread',
      conversation: groupId.toLowerCase(),
      threadRoot: rootId,
      payload: {
        'groupId': groupId.toLowerCase(),
        'rootId': rootId,
        'event': event,
        'title': ?title,
      },
    ),
  );

  Future<void> recordReaction(BotReaction r) async {
    _events.add(
      AgentEvent(
        type: 'reaction',
        conversation: r.conversationId,
        payload: {
          'messageId': r.targetId,
          'sender': _sender(r.senderId),
          'emoji': r.emoji,
        },
      ),
    );
  }

  /// An edit or delete of a message in [conversation].
  Future<void> recordEdit(
    String conversation,
    String messageId, {
    String? text,
    bool deleted = false,
  }) async {
    await history?.update(messageId, text: text, deleted: deleted);
    _events.add(
      AgentEvent(
        type: deleted ? 'delete' : 'edit',
        conversation: conversation,
        payload: {'messageId': messageId},
      ),
    );
  }

  /// A form answer. Values of a sensitive form never leave here, and no
  /// answer is ever stored in the history.
  Future<void> recordFormResponse(BotFormResponse r) async {
    _events.add(
      AgentEvent(
        type: 'form_response',
        conversation: r.conversationId,
        payload: {
          'messageId': r.messageId,
          'sender': _sender(r.senderId),
          'state': r.state.name,
          if (!r.sensitive && r.state == BotFormState.submitted)
            'values': r.answers,
        },
      ),
    );
  }

  /// A button press on one of the bot's messages.
  void recordAction({
    required String conversation,
    required String messageId,
    required String actionId,
    required String senderId,
  }) => _events.add(
    AgentEvent(
      type: 'action',
      conversation: conversation,
      payload: {
        'messageId': messageId,
        'actionId': actionId,
        'sender': _sender(senderId),
      },
    ),
  );

  /// The hub's `SpaceChanged {spaceId, reason, scopeId?}`.
  void recordSpaceChanged(Map<String, dynamic> e) {
    final spaceId = (e['spaceId'] as String?)?.toLowerCase();
    if (spaceId == null) return;
    _events.add(
      AgentEvent(
        type: 'space',
        spaceId: spaceId,
        payload: {
          'spaceId': spaceId,
          'reason': e['reason'],
          'scopeId': ?e['scopeId'],
        },
      ),
    );
  }

  /// The hub's `GroupChanged {groupId}` hint (fed from
  /// [CallTypeBot.groupChanges]).
  void recordGroupChanged(String groupId) {
    final id = groupId.toLowerCase();
    bot.invalidateGroups(id);
    if (!_groupChanges.isClosed) _groupChanges.add(id);
  }

  /// A member was added, removed or changed role in a space or group.
  void recordMemberChanged({
    String? spaceId,
    String? groupId,
    required String deviceId,
    required String change,
  }) {
    if (groupId != null) bot.invalidateGroups(groupId);
    _events.add(
      AgentEvent(
        type: 'member',
        conversation: groupId?.toLowerCase(),
        spaceId: spaceId?.toLowerCase(),
        payload: {
          'spaceId': ?spaceId?.toLowerCase(),
          'groupId': ?groupId?.toLowerCase(),
          'deviceId': deviceId.toLowerCase(),
          'change': change,
        },
      ),
    );
  }

  Future<void> _rememberSent(
    String messageId,
    String conversation,
    String? text, {
    String? threadRoot,
    String kind = 'text',
    String type = 'text',
    String? body,
    String? groupId,
  }) async {
    _sent[messageId] = conversation.toLowerCase();
    final h = history;
    if (h == null) return;
    await h.add(
      HistoryRecord(
        messageId: messageId,
        conversation: conversation,
        senderId: selfId,
        createdAt: DateTime.now(),
        kind: kind,
        type: type,
        text: text,
        body: body,
        threadRoot: threadRoot,
        senderHandle: bot.handle,
        senderName: bot.displayName,
        senderIsBot: true,
      ),
      messageType: type,
      business: await _isBusiness(groupId),
    );
  }

  // -- Invoke ---------------------------------------------------------------

  /// `to` / `conversation` as the runtime addresses it: a group id stays,
  /// a peer identity id becomes its handle.
  Future<String> _address(String ref) async {
    if (RegExp(r'^[Cc][Tt]-').hasMatch(ref)) return ref.toUpperCase();
    final id = ref.toLowerCase();
    if (await group(id) != null) return id;
    final profile = await bot.peerProfile(id);
    final handle = profile?.handle;
    if (handle == null) throw AgentException.notFound('unknown_conversation');
    return handle;
  }

  Future<String> _conversationOf(String ref) async {
    if (RegExp(r'^[Cc][Tt]-').hasMatch(ref)) return _identity(ref);
    return ref.toLowerCase();
  }

  Future<String> _ownMessage(String messageId) async {
    final conv = await conversationOfMessage(messageId);
    if (conv == null) throw AgentException.notFound('unknown_message');
    final own =
        _sent.containsKey(messageId) ||
        (await history?.get(messageId))?.senderId == selfId;
    if (!own) throw AgentException.forbidden('not_own_message');
    return conv;
  }

  @override
  Future<Object?> invoke(
    String method,
    Map<String, Object?> p,
    InvokeContext context,
  ) async {
    try {
      return await _invoke(method, p, context);
    } on AgentException {
      rethrow;
    } on BotSendException catch (e) {
      throw AgentException.forbidden(e.code ?? 'send_refused');
    } on ArgumentError catch (e) {
      throw AgentException.invalidParams('invalid_params', e.name);
    } on ParallelWaitError<Object?, (AsyncError?, AsyncError?)> catch (e) {
      final inner = e.errors.$1?.error ?? e.errors.$2?.error;
      if (inner is DioException) throw _dioError(inner);
      throw AgentException(AgentErrorCode.serverError);
    } on DioException catch (e) {
      throw _dioError(e);
    } catch (e, st) {
      final mapped = spaceError(e);
      if (mapped.code == AgentErrorCode.serverError) {
        // Type and place only: the error text may quote message content.
        log('Agent: $method failed: ${e.runtimeType}');
        assert(() {
          log('$e\n$st');
          return true;
        }());
      }
      throw mapped;
    }
  }

  static AgentException _dioError(DioException e) {
    final status = e.response?.statusCode;
    if (status == null) return AgentException(AgentErrorCode.offline);
    final data = e.response?.data;
    return AgentException.fromStatus(
      status,
      data is Map ? (data['code'] ?? data['error']) as String? : null,
    );
  }

  Future<Object?> _invoke(
    String method,
    Map<String, Object?> p,
    InvokeContext context,
  ) async {
    String s(String k) => p[k] as String;
    String? o(String k) => p[k] as String?;
    switch (method) {
      case 'identity.get':
        return {
          'deviceId': selfId,
          'handle': bot.handle,
          'displayName': bot.displayName,
          'isBot': true,
          'apiUrl': apiUrl,
        };
      case 'identity.setName':
        await bot.setDisplayName(s('displayName'));
        return {};
      case 'contacts.list':
        return await _contacts();
      case 'contacts.add':
        final id = await _identity(s('handle'));
        final profile = await bot.peerProfile(id);
        final row = {
          'deviceId': id,
          'handle': profile?.handle ?? s('handle').toUpperCase(),
          'displayName': profile?.displayName,
          'isBot': profile?.isBot ?? false,
        };
        final all = await _contacts()
          ..removeWhere((c) => c['deviceId'] == id)
          ..add(row);
        await bot.writeBridgeState(_contactsKey, jsonEncode(all));
        return row;
      case 'contacts.remove':
        final id = await _identity(s('handle'));
        final all = await _contacts()
          ..removeWhere((c) => c['deviceId'] == id);
        await bot.writeBridgeState(_contactsKey, jsonEncode(all));
        return {};
      case 'spaces.list':
        return await spaces.list();
      case 'spaces.get':
        return await spaces.get(s('spaceId'));
      case 'spaces.create':
        final r = await spaces.create(
          name: s('name'),
          description: o('description'),
          emoji: o('emoji'),
          defaultChannelName: o('defaultChannelName'),
        );
        return {'spaceId': r.spaceId, 'defaultChannelId': r.defaultChannelId};
      case 'spaces.update':
        await spaces.update(
          s('spaceId'),
          name: o('name'),
          description: o('description'),
          emoji: o('emoji'),
          categories: (p['categories'] as List?)
              ?.map(
                (c) =>
                    (id: (c as Map)['id'] as String, name: c['name'] as String),
              )
              .toList(),
          order: (p['order'] as List?)?.cast<String>(),
          settings: (p['settings'] as Map?)?.cast<String, Object?>(),
        );
        return {};
      case 'spaces.delete':
        await spaces.delete(s('spaceId'));
        return {};
      case 'spaces.leave':
        await spaces.leave(s('spaceId'));
        return {};
      case 'spaces.transferOwnership':
        await spaces.setRole(
          s('spaceId'),
          await _identity(s('handle')),
          'owner',
        );
        return {};
      case 'spaces.setDefaultChannel':
        await spaces.setDefaultChannel(s('spaceId'), s('groupId'));
        return {};
      case 'spaces.members.add':
        return await spaces.addMember(
          s('spaceId'),
          await _identity(s('handle')),
        );
      case 'spaces.members.remove':
        await spaces.removeMember(s('spaceId'), await _identity(s('handle')));
        return {};
      case 'spaces.members.setRole':
        await spaces.setRole(
          s('spaceId'),
          await _identity(s('handle')),
          s('role'),
        );
        return {};
      case 'spaces.invites.create':
        final hours = p['expiresInHours'] as int?;
        final r = await spaces.createInvite(
          s('spaceId'),
          expiresAt: hours == null
              ? null
              : DateTime.now().toUtc().add(Duration(hours: hours)),
          maxUses: p['maxUses'] as int?,
          allowBots: p['allowBots'] as bool? ?? false,
        );
        return {'inviteId': r.inviteId, 'link': r.link};
      case 'spaces.invites.list':
        return await spaces.invites(s('spaceId'));
      case 'spaces.invites.revoke':
        await spaces.revokeInvite(s('spaceId'), s('inviteId'));
        return {};
      case 'spaces.join':
        final r = await spaces.join(s('link'));
        return {'spaceId': r.spaceId, 'channels': r.channels};
      case 'channels.list':
        return await spaces.channels(s('spaceId'));
      case 'channels.create':
        final members = [
          for (final h in (p['members'] as List? ?? const []))
            await _identity(h as String),
        ];
        final bots = [
          for (final h in (p['bots'] as List? ?? const []))
            await _identity(h as String),
        ];
        final id = await spaces.createChannel(
          s('spaceId'),
          name: s('name'),
          visibility: s('visibility'),
          memberIds: members,
          botIds: bots,
          category: o('category'),
        );
        return {'groupId': id};
      case 'channels.update':
        await spaces.updateChannel(
          s('groupId'),
          name: o('name'),
          description: o('description'),
          archived: p['archived'] as bool?,
          category: o('category'),
          clearCategory: p.containsKey('category') && p['category'] == null,
        );
        return {};
      case 'channels.setVisibility':
        await spaces.setVisibility(s('groupId'), s('visibility'));
        return {};
      case 'channels.delete':
        await spaces.deleteChannel(s('groupId'));
        return {};
      case 'channels.members.add':
        await bot.addGroupMember(s('groupId'), await _identity(s('handle')));
        return {};
      case 'channels.members.remove':
        await bot.removeGroupMember(s('groupId'), await _identity(s('handle')));
        return {};
      case 'groups.create':
        final ids = [
          for (final h in p['members'] as List) await _identity(h as String),
        ];
        final id = await bot.createGroup(name: s('name'), memberIds: ids);
        final topic = o('topic');
        if (topic != null && topic.trim().isNotEmpty) {
          await bot.setGroupTopic(id, topic);
        }
        return {'groupId': id};
      case 'groups.members.list':
        final info = await bot.group(s('groupId'));
        return [
          for (final m in info.members)
            {
              'deviceId': m.deviceId,
              'handle': m.handle,
              'displayName': m.displayName,
              'isBot': m.isBot,
              'role': m.role,
              'joinedAt': null,
            },
        ];
      case 'groups.leave':
        await bot.leaveGroup(s('groupId'));
        return {};
      case 'topic.get':
        final t = await bot.groupTopic(s('groupId'));
        return {'topic': t?.topic, 'version': t?.version};
      case 'topic.set':
        final t = await bot.setGroupTopic(s('groupId'), s('topic'));
        return {'topic': t.topic, 'version': t.version};
      case 'canvas.get':
        return await spaces.canvas(s('scopeId')) ??
            (throw AgentException.notFound('no_canvas'));
      case 'canvas.set':
        final r = await spaces.setCanvas(
          s('scopeId'),
          s('text'),
          summary: o('summary'),
        );
        return {'result': r.result, 'version': r.version};
      case 'threads.list':
        return await _threads(s('groupId'));
      case 'threads.start':
        final sent = await bot.startThread(
          groupId: s('groupId'),
          rootMessageId: s('rootMessageId'),
          title: s('title'),
        );
        _sent[sent.id] = s('groupId').toLowerCase();
        return {'rootId': s('rootMessageId')};
      case 'threads.rename':
      case 'threads.archive':
      case 'threads.reopen':
        await bot.threadEvent(
          groupId: s('groupId'),
          rootId: s('rootId'),
          event: switch (method) {
            'threads.rename' => ThreadEvent.rename,
            'threads.archive' => ThreadEvent.archive,
            _ => ThreadEvent.unarchive,
          },
          title: o('title'),
        );
        return {};
      case 'threads.markRead':
      case 'threads.setNotify':
        // A bot has no unread badge or notification; the choice is kept so
        // `threads.list` reports it back. Each method changes only its own
        // key: setNotify must not mark the thread read, nor markRead reset
        // the notify mode.
        // Both live in ONE record, and the RPC server runs calls
        // concurrently: the read-modify-write is serialized per thread, or
        // an overlapping markRead and setNotify would both report success
        // while the later write erased the other's change.
        final key = _threadPrefsKey(s('groupId'), s('rootId'));
        final groupId = s('groupId');
        final rootId = s('rootId');
        final notify = method == 'threads.setNotify' ? s('notify') : null;
        final previous = _threadPrefsWrites[key] ?? Future<void>.value();
        final write = previous.catchError((Object _) {}).then((_) async {
          final prefs = await _threadPrefs(groupId, rootId);
          if (notify == null) {
            prefs['read'] = DateTime.now().toUtc().toIso8601String();
          } else {
            prefs['notify'] = notify;
          }
          await bot.writeBridgeState(key, jsonEncode(prefs));
        });
        _threadPrefsWrites[key] = write;
        try {
          await write;
        } finally {
          if (identical(_threadPrefsWrites[key], write)) {
            _threadPrefsWrites.remove(key);
          }
        }
        return {};
      case 'messages.send':
        // The runtime's send has no reply quote, mentions, silent flag or
        // run options yet. Dropping them would send something other than
        // what was asked (a "silent" message that notifies), so a request
        // that needs one is refused before anything is sent.
        final unsupported = [
          if (p['replyTo'] != null) 'replyTo',
          if ((p['mentions'] as List?)?.isNotEmpty ?? false) 'mentions',
          if (p['silent'] == true) 'silent',
          if (p['run'] != null) 'run',
        ];
        if (unsupported.isNotEmpty) {
          throw AgentException.invalidParams('unsupported_param', {
            'params': unsupported,
          });
        }
        final to = await _address(s('to'));
        final actions = [
          for (final a in (p['actions'] as List? ?? const []))
            MessageButton(
              id: (a as Map)['id'] as String,
              label: a['label'] as String,
            ),
        ];
        final sent = await bot.send(
          to: to,
          text: s('text'),
          actions: actions,
          threadRoot: o('threadRoot'),
        );
        await _rememberSent(
          sent.id,
          groupId: sent.groupId,
          sent.conversationId,
          s('text'),
          threadRoot: o('threadRoot'),
        );
        return {'messageId': sent.id, 'queued': false};
      case 'messages.sendFile':
        return await _sendFile(p, context);
      case 'messages.fetchFile':
        return await _fetchFile(s('messageId'));
      case 'messages.edit':
        final conv = await _ownMessage(s('messageId'));
        await bot.editMessage(
          to: await _address(conv),
          messageId: s('messageId'),
          text: s('text'),
        );
        await history?.update(s('messageId'), text: s('text'));
        return {};
      case 'messages.delete':
        final conv = await _ownMessage(s('messageId'));
        await bot.deleteMessage(
          to: await _address(conv),
          messageId: s('messageId'),
        );
        await history?.update(s('messageId'), deleted: true);
        return {};
      case 'messages.react':
        await bot.sendReaction(
          to: await _address(s('conversation')),
          targetMessageId: s('messageId'),
          emoji: s('emoji'),
        );
        return {};
      case 'messages.pin':
        await bot.pin(
          to: await _address(s('conversation')),
          messageId: s('messageId'),
          pinned: p['pinned'] as bool,
        );
        return {};
      case 'polls.create':
        final sent = await bot.sendPoll(
          to: await _address(s('to')),
          question: s('question'),
          options: (p['options'] as List).cast<String>(),
          multiple: p['multiple'] as bool? ?? false,
        );
        await _rememberSent(
          sent.id,
          groupId: sent.groupId,
          sent.conversationId,
          s('question'),
          kind: 'poll',
        );
        return {'messageId': sent.id};
      case 'polls.vote':
        final conv =
            await conversationOfMessage(s('messageId')) ??
            (throw AgentException.notFound('unknown_message'));
        await bot.votePoll(
          to: await _address(conv),
          pollMessageId: s('messageId'),
          options: (p['options'] as List).cast<int>(),
        );
        return {};
      case 'forms.send':
        final form =
            FormRequest.tryParse(p['form']) ??
            (throw AgentException.invalidParams('invalid_form'));
        final sent = await bot.sendForm(
          to: await _address(s('to')),
          form: form,
        );
        _sent[sent.messageId] = (await _conversationOf(s('to')));
        return {
          'messageId': sent.messageId,
          'expiresAt': form.expiresAt.toUtc().toIso8601String(),
        };
      case 'ask.send':
        return await _ask(p, context);
      case 'mute.set':
        final until = o('until');
        await bot.setMute(
          to: await _address(s('conversation')),
          mute: MuteSetting(
            mode: MuteMode.parse(s('mode')),
            until: until == null ? null : DateTime.parse(until),
          ),
        );
        return {};
      case 'bot.setCommands':
        await bot.setCommands([
          for (final c in p['commands'] as List)
            BotCommand(
              command: (c as Map)['command'] as String,
              description: c['description'] as String? ?? '',
            ),
        ]);
        return {};
      case 'bot.setRunOptions':
        final raw = p['options'];
        await bot.setRunOptions(
          raw == null
              ? null
              : (BotRunOptions.fromJson(raw) ??
                    (throw AgentException.invalidParams(
                      'invalid_run_options',
                    ))),
        );
        return {};
    }
    throw AgentException(AgentErrorCode.methodNotFound);
  }

  /// The tail of the write chain per thread prefs key (see `threads.markRead`).
  final _threadPrefsWrites = <String, Future<void>>{};

  static String _threadPrefsKey(String groupId, String rootId) =>
      'agent:thread:${groupId.toLowerCase()}:$rootId';

  /// The local read / notify choice of a thread (`threads.markRead`,
  /// `threads.setNotify`); empty when none was made.
  Future<Map<String, Object?>> _threadPrefs(
    String groupId,
    String rootId,
  ) async {
    final raw = await bot.readBridgeState(_threadPrefsKey(groupId, rootId));
    if (raw == null) return {};
    try {
      return (jsonDecode(raw) as Map).cast<String, Object?>();
    } catch (_) {
      return {};
    }
  }

  Future<List<Map<String, Object?>>> _threads(String groupId) async {
    final g = groupId.toLowerCase();
    final h = history;
    // Reply times per root, oldest first, for counts and unread.
    final replies = <String, List<DateTime>>{};
    if (h != null) {
      final page = await h.list(g, limit: 100000);
      for (final r in page.messages.reversed) {
        final root = r.threadRoot;
        if (root == null) continue;
        (replies[root] ??= []).add(r.createdAt.toUtc());
      }
    }
    final roots = <String>{...replies.keys, ...await bot.threadKeys(g)};
    final out = <Map<String, Object?>>[];
    for (final root in roots) {
      // Title, creator and archived come from the runtime's canonical
      // thread state (the start / rename / archive events it applied); the
      // read mark and notify mode are the agent's own choices.
      final info = await bot.threadInfo(g, root);
      final prefs = await _threadPrefs(g, root);
      final times = replies[root] ?? const <DateTime>[];
      final read = DateTime.tryParse(prefs['read'] as String? ?? '');
      final createdBy =
          info?['createdBy'] as String? ??
          (info?['startedByBot'] == true ? selfId : null);
      out.add({
        'groupId': g,
        'rootId': root,
        'title': info?['title'] as String? ?? '',
        'createdBy': createdBy,
        'archived': info?['archived'] == true,
        'replyCount': times.length,
        'lastActivityAt': times.isEmpty ? null : times.last.toIso8601String(),
        'unreadCount': read == null
            ? times.length
            : times.where((t) => t.isAfter(read)).length,
        // Null until setNotify: the bot never chose a mode.
        'notify': prefs['notify'] as String?,
      });
    }
    return out;
  }

  Future<Object?> _sendFile(
    Map<String, Object?> p,
    InvokeContext context,
  ) async {
    // The runtime's file send has no thread root yet. Dropping it would
    // post a thread attachment into the parent conversation while the call
    // reports success, so it is refused before anything is uploaded.
    if (p['threadRoot'] != null) {
      throw AgentException.invalidParams('unsupported_param', {
        'params': ['threadRoot'],
      });
    }
    final bytes =
        context.fileBytes ?? (throw AgentException.invalidParams('no_content'));
    final name =
        p['filename'] as String? ??
        (p['path'] as String?)?.split(RegExp(r'[/\\]')).last ??
        'file';
    // The runtime streams from disk; the bytes go to a private temp file
    // that is deleted right after (never a path the caller chose).
    final dir = await Directory.systemTemp.createTemp('jay-agent-');
    try {
      await restrictMode(dir.path, mode: '700');
      final safe = name.replaceAll(RegExp(r'[/\\\x00]'), '_');
      final f = File('${dir.path}/$safe');
      await f.writeAsBytes(bytes, flush: true);
      final sent = await bot.sendFile(
        to: await _address(p['to'] as String),
        path: f.path,
        name: safe,
        caption: p['caption'] as String?,
      );
      await _rememberSent(
        sent.id,
        groupId: sent.groupId,
        sent.conversationId,
        p['caption'] as String?,
        kind: 'file',
        type: 'media',
      );
      return {'messageId': sent.id, 'queued': false};
    } finally {
      await dir.delete(recursive: true);
    }
  }

  Future<Object?> _fetchFile(String messageId) async {
    final h = history ?? (throw AgentException.notFound('history_off'));
    final r = await h.get(messageId);
    final raw = r?.body;
    if (r == null || raw == null || r.type != 'media') {
      throw AgentException.notFound('no_file');
    }
    final stored = jsonDecode(raw) as Map<String, dynamic>;
    final attachment = bot.attachmentOf(
      media: stored['media'],
      inlineBody: stored['inline'] as String?,
    );
    if (attachment == null) throw AgentException.notFound('no_file');
    final bytes = await attachment.readBytes(
      maxBytes: defaultAgentFileMaxBytes,
    );
    return {'filename': attachment.name, 'contentBase64': base64Encode(bytes)};
  }

  Future<Object?> _ask(Map<String, Object?> p, InvokeContext context) async {
    final h = history ?? (throw AgentException.notFound('history_off'));
    final botHandle = (p['bot'] as String).toUpperCase();
    final botId = await _identity(botHandle);
    final directory = await searchDirectory();
    final search = MessageSearch(source: h, directory: directory);
    final query = SearchQuery.parse(
      'ask:@$botHandle ${p['query'] ?? ''} ${p['question']}',
      now: DateTime.now(),
    );
    final builder = AskBuilder(search: search, roster: _Roster(this));
    final AskPreview preview;
    try {
      preview = await builder.preview(
        query: query,
        bot: BotRef(identityId: botId, name: botHandle, handle: botHandle),
      );
    } on AskBuildException catch (e) {
      throw AgentException.invalidParams(e.problem.name);
    }
    // No interactive preview: only sources where the target bot is a
    // member, and (for a run) only conversations the initiator is in.
    var confirmed = preview;
    for (final src in preview.sources) {
      var include = src.boundary == AskBoundary.botIsMember;
      final initiator = context.initiatorId;
      if (include && initiator != null) {
        final g = await group(src.conversationId);
        include = g != null
            ? g.isMember(initiator)
            : src.conversationId == initiator;
      }
      if (include != src.included) {
        confirmed = confirmed.withSource(src.key, included: include);
      }
    }
    final out = await AskBuilder.finalize(
      confirmed,
      current: directory,
      source: h,
    );
    // WHY refuse: the `ask` key is the read-only marker for the receiving
    // bot. A question whose marker cannot be encoded (too large once JSON
    // escaped) would arrive as ordinary chat and could start a turn with
    // tools enabled, so nothing is sent at all.
    final marker = out.ask;
    if (marker == null) {
      throw AgentException.invalidParams('question_too_long');
    }
    final sent = await bot.sendAsk(to: botHandle, body: out.body, ask: marker);
    _sent[sent.id] = botId;
    return {
      'messageId': sent.id,
      'count': out.sent.length,
      'truncated': confirmed.truncated,
      'sources': {for (final i in out.sent) i.conversationId}.toList(),
    };
  }

  Future<void> close() async {
    await _groupSub.cancel();
    await _groupChanges.close();
    await _events.close();
  }
}

class _Roster implements AskRoster {
  _Roster(this._b);

  final BotAgentBackend _b;

  @override
  Future<AskMembership> botMembership(
    String conversationId,
    String botId,
  ) async {
    final g = await _b.group(conversationId);
    if (g == null || !g.isMember(botId)) return AskMembership.none;
    // The roster the bot reads has no join time; unknown counts as "not a
    // member" in the ask builder (fail closed), so group excerpts are only
    // sent once the roster carries it. The asking agent's own 1:1 with the
    // target bot is always a member source.
    return const AskMembership(member: true);
  }
}

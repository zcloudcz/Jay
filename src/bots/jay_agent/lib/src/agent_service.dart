// ---------------------------------------------------------------------------
// agent_service.dart - the JSON-RPC core of the agent daemon
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 2.1-2.4, 3, 4.
//
// Every request goes through ONE pipeline, whatever transport carried it
// (Unix socket, named pipe, the bridge's loopback /rpc, MCP in S26), so a
// direct JSON-RPC call gets exactly the answer a tool call gets:
//
//   token -> method -> params schema -> operator-only / bytes-not-paths ->
//   AGENT_ALLOW -> targets -> RunScope (data, audience, min(bot,initiator))
//   -> sensitive forms -> rate limit -> confirmation -> backend -> per-hit
//   filtering -> audit line
//
// Run-token checks are made at the moment of the request, each hit and each
// event when it is DELIVERED, with membership looked up fresh (cached at
// most 60 s, dropped on every space or member event). A failed lookup is a
// refusal.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:calltype_bot/calltype_bot.dart'
    show BotRunStopped, BotScope, FormRequest, RunHandle;
import 'package:calltype_core/search/message_search.dart';
import 'package:calltype_core/search/search_query.dart';

import 'backend.dart';
import 'confirm.dart';
import 'errors.dart';
import 'events.dart';
import 'exposure.dart';
import 'files.dart';
import 'guards.dart';
import 'history_store.dart';
import 'methods.dart';
import 'rules.dart';
import 'schema.dart' show handlePattern;
import 'tokens.dart';

/// `AGENT_DM`: whom a run with scope `agent` may write 1:1.
enum DmMode {
  /// Only the initiator (default).
  initiator,

  /// The initiator or a contact of the bot.
  contacts;

  static DmMode parse(String? v) => switch (v?.trim()) {
    null || '' || 'initiator' => initiator,
    'contacts' => contacts,
    _ => throw FormatException('AGENT_DM: "$v" is not initiator or contacts'),
  };
}

/// Default attachment limit over the socket (`AGENT_FILE_MAX_BYTES`). The
/// bytes travel base64 in one JSON line, so it is far below the media cap.
const defaultAgentFileMaxBytes = 50 * 1024 * 1024;

/// The meta method behind MCP `tools/list` (S26): `{tools: [method],
/// kind: "operator"|"run"}` for the calling token. Every token may call it.
const agentToolsMethod = 'agent.tools';

class AgentConfig {
  AgentConfig({
    AllowList? allow,
    this.confirm = ConfirmMode.untrusted,
    this.dm = DmMode.initiator,
    this.maxFileBytes = defaultAgentFileMaxBytes,
    String? fileRoot,
    this.membershipTtl = const Duration(seconds: 60),
  }) : allow = allow ?? AllowList(defaultAgentAllow),
       fileRoot =
           fileRoot ??
           Platform.environment['HOME'] ??
           Platform.environment['USERPROFILE'] ??
           Directory.current.path;

  /// Reads `AGENT_ALLOW`, `AGENT_CONFIRM`, `AGENT_DM`,
  /// `AGENT_FILE_MAX_BYTES` and `AGENT_FILE_ROOT`.
  factory AgentConfig.fromEnvironment(Map<String, String> env) => AgentConfig(
    allow: AllowList.parse(env['AGENT_ALLOW']),
    confirm: ConfirmMode.parse(env['AGENT_CONFIRM']),
    dm: DmMode.parse(env['AGENT_DM']),
    maxFileBytes:
        int.tryParse(env['AGENT_FILE_MAX_BYTES'] ?? '') ??
        defaultAgentFileMaxBytes,
    fileRoot: env['AGENT_FILE_ROOT'],
  );

  final AllowList allow;
  final ConfirmMode confirm;
  final DmMode dm;
  final int maxFileBytes;

  /// Operator `path` reads must stay below it.
  final String fileRoot;
  final Duration membershipTtl;
}

/// Additional lookup for search: names of conversations and people.
abstract interface class SearchDirectorySource {
  Future<SearchDirectory> searchDirectory();
}

/// What a request touches, resolved once.
class _Touched {
  /// Conversation ids (group id or peer identity id), lower case.
  final conversations = <String>{};

  /// Space ids the request names itself (`spaceId`, a space `scopeId`).
  /// The parent space of a named channel is NOT here: it is metadata for
  /// the management rules (in [spaceViews]), not a second target, so a
  /// thread call in the run's own channel stays in the run's conversation.
  final spaces = <String>{};

  /// Group views of touched groups (by id).
  final groups = <String, GroupView>{};
  final spaceViews = <String, SpaceView>{};

  /// `canvas.set` / `canvas.get` names the space canvas.
  bool scopeIsSpace = false;

  /// Ids for the audit line (never text).
  final ids = <String>[];
}

class AgentService {
  AgentService({
    required this.backend,
    TokenRegistry? tokens,
    AgentConfig? config,
    AuditSink? audit,
    this.history,
    this.confirmer,
    this.exposure = const AgentToolsGate.forTests(),
    EventLog? events,
    RateLimiter? rateLimiter,
    DateTime Function()? now,
    void Function(String line)? log,
  }) : log = log ?? ((_) {}),
       tokens = tokens ?? TokenRegistry(),
       config = config ?? AgentConfig(),
       audit = audit ?? MemoryAuditLog(),
       events = events ?? EventLog(now: now),
       rate = rateLimiter ?? RateLimiter(now: now),
       _now = now ?? DateTime.now {
    _backendEvents = backend.events.listen(_onBackendEvent);
    _groupChanges = backend.groupChanges.listen(_onGroupChanged);
    _revokedSub = this.tokens.revoked.listen(rate.forget);
  }

  final AgentBackend backend;

  /// Operational log (never message text or params).
  final void Function(String line) log;
  final TokenRegistry tokens;
  final AgentConfig config;
  final AuditSink audit;

  /// Null = `AGENT_HISTORY=off`.
  final HistoryStore? history;

  /// Null = every confirmation is answered Deny (fail closed).
  final Confirmer? confirmer;

  /// The `AGENT_TOOLS` gate of the bridge (S26): a closed gate mints no run
  /// token at all. Bridges always pass their decided gate; `jay run` passes
  /// [AgentToolsGate.off] (operator tokens only). The default is for tests
  /// of the library.
  final AgentToolsGate exposure;
  final EventLog events;
  final RateLimiter rate;
  final DateTime Function() _now;

  late final StreamSubscription<AgentEvent> _backendEvents;
  late final StreamSubscription<String> _groupChanges;
  late final StreamSubscription<String> _revokedSub;

  final _groupCache = <String, ({DateTime at, Future<GroupView?> view})>{};
  final _spaceCache = <String, ({DateTime at, Future<SpaceView?> view})>{};

  // -- Tokens ---------------------------------------------------------------

  /// Mints a run token (bridges, S26). It dies with [handle]. Throws
  /// [AgentToolsRefused] when [exposure] is closed (mode unisolated, a
  /// refused platform, or tools off): no token exists there at all.
  String mintRunToken(RunScope scope, {RunHandle? handle}) {
    if (!exposure.enabled) throw AgentToolsRefused(exposure.message);
    return tokens.mint(scope, handle: handle);
  }

  /// The MCP-exposed methods [token] may call NOW (`agent.tools`, S26):
  /// in `AGENT_ALLOW`, not streaming, and for a run token within its scope
  /// (the left column without `agent`). The MCP server lists exactly these
  /// as tools and reports a change with `notifications/tools/list_changed`.
  /// A listed tool can still be refused for its target: the full check runs
  /// on every call.
  List<String> toolsFor(AgentToken token) => [
    for (final m in agentMethods)
      if (m.mcp &&
          !m.stream &&
          config.allow.allows(m.name) &&
          _mayCall(m, token))
        m.name,
  ];

  static bool _mayCall(AgentMethod m, AgentToken token) {
    if (token.isOperator) return true;
    if (m.operatorOnly) return false;
    final scope = token.scope;
    if (scope == null) return false;
    return scope.agent || (m.baseRun && !m.needsAgent);
  }

  /// The initiator's authorization may have changed (a new delegation
  /// list, a membership event): every run token is checked again; one whose
  /// initiator lost `chat` or left the conversation is revoked, one whose
  /// initiator lost `agent` drops to the left column (section 2.3).
  Future<void> authorizationChanged() async {
    invalidate();
    await tokens.reauthorize((scope) async {
      final scopes = await backend.scopesOf(
        scope.initiatorId,
        scope.conversationKey,
      );
      if (!scopes.contains(BotScope.chat)) return RunAuthorization.revoke;
      if (!await _isMember(scope.initiatorId, scope.conversationId)) {
        return RunAuthorization.revoke;
      }
      if (scope.agent && !scopes.contains(BotScope.agent)) {
        return RunAuthorization.dropAgent;
      }
      return RunAuthorization.keep;
    });
  }

  /// Drops cached memberships and roles.
  void invalidate() {
    _groupCache.clear();
    _spaceCache.clear();
  }

  void _onBackendEvent(AgentEvent e) {
    events.add(e);
    if (e.type == 'space' || e.type == 'member') {
      unawaited(authorizationChanged());
    }
  }

  /// A hub `GroupChanged` hint (a member added, removed or re-roled in a
  /// standalone group or a channel). Without it a removed initiator kept
  /// the cached membership, and with it the run token, for up to the 60 s
  /// cache lifetime.
  void _onGroupChanged(String groupId) {
    _groupCache.remove(groupId.toLowerCase());
    unawaited(authorizationChanged());
  }

  // -- Membership lookups (cached <= membershipTtl) -------------------------

  Future<GroupView?> _group(String id) {
    final key = id.toLowerCase();
    final hit = _groupCache[key];
    final now = _now();
    if (hit != null && now.difference(hit.at) < config.membershipTtl) {
      return hit.view;
    }
    final view = backend.group(key);
    _groupCache[key] = (at: now, view: view);
    view.catchError((Object _) {
      _groupCache.remove(key);
      return null;
    });
    return view;
  }

  Future<SpaceView?> _space(String id) {
    final key = id.toLowerCase();
    final hit = _spaceCache[key];
    final now = _now();
    if (hit != null && now.difference(hit.at) < config.membershipTtl) {
      return hit.view;
    }
    final view = backend.space(key);
    _spaceCache[key] = (at: now, view: view);
    view.catchError((Object _) {
      _spaceCache.remove(key);
      return null;
    });
    return view;
  }

  /// [identityId] is in conversation [conversation] (a group member, or the
  /// peer of the 1:1). A failed lookup = not a member.
  Future<bool> _isMember(String identityId, String conversation) async {
    final id = identityId.toLowerCase();
    final c = conversation.toLowerCase();
    try {
      final g = await _group(c);
      if (g != null) return g.isMember(id);
    } catch (_) {
      return false;
    }
    return c == id;
  }

  // -- JSON-RPC entry -------------------------------------------------------

  /// Handles one decoded request; returns the response, or null for a
  /// notification (no `id`).
  Future<Map<String, Object?>?> handle(Object? request) async {
    Object? id;
    try {
      if (request is! Map || request['jsonrpc'] != '2.0') {
        throw AgentException(AgentErrorCode.invalidRequest);
      }
      id = request['id'];
      final method = request['method'];
      if (method is! String) {
        throw AgentException(AgentErrorCode.invalidRequest);
      }
      final auth = request['auth'];
      if (auth != null && auth is! String) {
        throw AgentException(AgentErrorCode.invalidRequest);
      }
      final token = tokens.resolve(auth as String?);
      if (token == null) {
        await _auditRefusal(null, method, const [], 'unauthorized');
        throw AgentException.unauthorized();
      }
      if (method == agentToolsMethod) {
        // Meta method of the MCP layer (arch-agent-api.md 6), not part of
        // the parity table: what this token may call now.
        final result = {'tools': toolsFor(token), 'kind': token.kind.name};
        return id == null
            ? null
            : {'jsonrpc': '2.0', 'id': id, 'result': result};
      }
      final params = request['params'] ?? <String, Object?>{};
      if (params is! Map) {
        throw AgentException.invalidParams(
          'invalid_params',
          'params must be an object',
        );
      }
      final m = agentMethodsByName[method];
      if (m != null && m.stream) {
        throw AgentException(
          AgentErrorCode.invalidRequest,
          'stream_needs_socket',
        );
      }
      final result = await call(method, params.cast<String, Object?>(), token);
      return id == null ? null : {'jsonrpc': '2.0', 'id': id, 'result': result};
    } on AgentException catch (e) {
      return {'jsonrpc': '2.0', 'id': id, 'error': e.toJson()};
    } catch (e, st) {
      log('Agent: request failed: ${e.runtimeType}');
      assert(() {
        log('$e\n$st');
        return true;
      }());
      return {
        'jsonrpc': '2.0',
        'id': id,
        'error': AgentException(AgentErrorCode.serverError).toJson(),
      };
    }
  }

  /// [handle] for a transport that accepts RUN tokens only (the model-side
  /// socket, hermes_bridge's `/rpc`): an operator token is answered as
  /// unknown, so a leaked operator token is useless from the model's side.
  Future<Map<String, Object?>?> handleRunOnly(Object? request) async {
    if (request is Map) {
      // A non-string `auth` is left to [handle], which answers it as an
      // invalid request (a cast here would escape as an uncaught error).
      final auth = request['auth'];
      final t = auth is String ? tokens.resolve(auth) : null;
      if (t != null && t.isOperator) {
        await _auditRefusal(
          null,
          '${request['method']}',
          const [],
          'unauthorized',
        );
        return {
          'jsonrpc': '2.0',
          'id': request['id'],
          'error': AgentException.unauthorized().toJson(),
        };
      }
    }
    return handle(request);
  }

  /// Runs [method] for [token]. Throws [AgentException].
  Future<Object?> call(
    String method,
    Map<String, Object?> params,
    AgentToken token,
  ) async {
    final m = agentMethodsByName[method];
    if (m == null) {
      throw AgentException(AgentErrorCode.methodNotFound);
    }
    final touched = _Touched();
    try {
      // AGENT_ALLOW first: a disallowed method learns nothing, not even
      // whether its params would have been valid.
      if (!config.allow.allows(m.name)) {
        throw AgentException.forbidden(ForbiddenReason.methodNotAllowed);
      }
      final problem = m.params.check(params);
      if (problem != null) {
        throw AgentException.invalidParams('invalid_params', problem);
      }
      final result = await _pipeline(m, params, token, touched);
      if (m.cls.mutating) await _audit(token, m.name, touched.ids, 'ok');
      return result;
    } on AgentException catch (e) {
      if (m.cls.mutating ||
          e.code == AgentErrorCode.forbidden ||
          e.code == AgentErrorCode.rateLimited ||
          e.code == AgentErrorCode.unauthorized) {
        await _audit(token, m.name, touched.ids, e.error);
      }
      rethrow;
    } on BotRunStopped {
      // The run is stopping: no new tool call after a stop (arch-steering
      // 3.6); for the caller its token is dead.
      await _audit(token, m.name, touched.ids, 'unauthorized');
      throw AgentException.unauthorized();
    }
  }

  Future<Object?> _pipeline(
    AgentMethod m,
    Map<String, Object?> params,
    AgentToken token,
    _Touched touched,
  ) async {
    final scope = token.scope;
    final run = !token.isOperator;
    if (run && m.operatorOnly) {
      throw AgentException.forbidden(ForbiddenReason.outOfScope);
    }
    if (run && params.containsKey('path')) {
      // Section 2.4: a run token never makes the daemon open a path.
      throw AgentException.invalidParams('path_not_allowed');
    }
    await _resolve(m, params, touched, strict: run);
    if (scope != null) await _checkRun(m, params, scope, touched);
    if (m.name == 'forms.send') await _checkForm(params, scope, touched);
    if (!rate.take(token.digest, m.cls)) {
      throw AgentException(AgentErrorCode.rateLimited);
    }
    final confirmed = scope != null && _needsConfirmation(m, scope, touched);
    if (confirmed) {
      final ok =
          await confirmer?.confirm(
            ConfirmRequest(
              runId: scope.runId,
              initiatorId: scope.initiatorId,
              conversationKey: scope.conversationKey,
              method: m.name,
              targets: List.unmodifiable(touched.ids),
            ),
          ) ??
          false;
      if (!ok) throw AgentException.forbidden(ForbiddenReason.notConfirmed);
      // The world may have changed while the person decided.
      if (!tokens.alive(token.digest)) throw AgentException.unauthorized();
    }
    final fileBytes = m.name == 'messages.sendFile'
        ? _fileBytes(params, operator: !run)
        : null;
    final context = InvokeContext(
      operator: !run,
      runId: scope?.runId,
      initiatorId: scope?.initiatorId,
      fileBytes: fileBytes,
    );
    Future<Object?> perform() async {
      // A pause for confirmation can last minutes: the initiator may have
      // lost `agent`, a role or a membership meanwhile. The decision taken
      // before the pause is not reused; it is taken again on fresh data,
      // inside the run's mutation guard, right before the backend acts.
      if (confirmed) await _recheck(m, params, token);
      return _perform(m, params, token, context);
    }

    final handle = token.handle;
    final result = handle != null && m.cls.mutating
        ? await handle.mutating(m.name, perform)
        : await perform();
    if (scope == null) return result;
    final filtered = await _filterResult(m, result, scope);
    // A read returns data only now, after backend calls and per-row
    // filtering that can take a while (a file fetch). The decision taken
    // before dispatch is not reused for the hand-over: `chat`, `agent` or a
    // membership revoked meanwhile must keep the bytes inside the daemon.
    // A mutation already happened under its own guard, so it only needs
    // the token to be alive to learn its result.
    if (m.cls.mutating) {
      if (!tokens.alive(token.digest)) throw AgentException.unauthorized();
    } else if (m.name != 'events.poll' && m.name != 'events.ack') {
      // (The event calls check visibility per event at delivery.)
      await _recheck(m, params, token);
    } else if (!tokens.alive(token.digest)) {
      throw AgentException.unauthorized();
    }
    return filtered;
  }

  /// The authorization of [token] for [m], taken again from scratch after
  /// a confirmation pause: the token must be alive, the initiator must
  /// still hold `chat` (and `agent` for a right-column call) and be in the
  /// run's conversation, and the targets are resolved and checked again
  /// with membership looked up fresh (the cache is bypassed).
  Future<void> _recheck(
    AgentMethod m,
    Map<String, Object?> params,
    AgentToken token,
  ) async {
    if (!tokens.alive(token.digest)) throw AgentException.unauthorized();
    var scope = token.scope;
    if (scope == null) throw AgentException.unauthorized();
    // Fresh lookups: what was cached before the pause may be stale.
    invalidate();
    final Set<BotScope> scopes;
    try {
      scopes = await backend.scopesOf(scope.initiatorId, scope.conversationKey);
    } catch (_) {
      throw AgentException.unauthorized();
    }
    if (!scopes.contains(BotScope.chat) ||
        !await _isMember(scope.initiatorId, scope.conversationId)) {
      throw AgentException.unauthorized();
    }
    if (scope.agent && !scopes.contains(BotScope.agent)) {
      scope = scope.withAgent(false);
    }
    final fresh = _Touched();
    await _resolve(m, params, fresh, strict: true);
    await _checkRun(m, params, scope, fresh);
    if (m.name == 'forms.send') await _checkForm(params, scope, fresh);
    // The token can die during these lookups too.
    if (!tokens.alive(token.digest)) throw AgentException.unauthorized();
  }

  // -- Targets --------------------------------------------------------------

  static final _handle = RegExp(handlePattern);

  /// Normalizes a conversation ref (handle -> identity id) and records it.
  Future<String> _conversationRef(String ref, _Touched t) async {
    String id;
    if (_handle.hasMatch(ref)) {
      final identity = await backend.identityOfHandle(ref.toUpperCase());
      if (identity == null) throw AgentException.notFound('unknown_handle');
      id = identity.toLowerCase();
    } else {
      id = ref.toLowerCase();
    }
    t.conversations.add(id);
    final g = await _group(id);
    if (g != null) t.groups[id] = g;
    t.ids.add(id);
    return id;
  }

  Future<void> _resolve(
    AgentMethod m,
    Map<String, Object?> params,
    _Touched t, {
    required bool strict,
  }) async {
    for (final target in m.targets) {
      final value = params[target.param];
      if (value is! String) continue;
      switch (target.kind) {
        case TargetKind.conversation:
          await _conversationRef(value, t);
        case TargetKind.message:
          t.ids.add(value);
          final conv = await backend.conversationOfMessage(value);
          if (conv == null) {
            // Without its conversation the scope cannot be checked.
            if (strict) throw AgentException.notFound('unknown_message');
            continue;
          }
          await _conversationRef(conv, t);
        case TargetKind.group:
          final id = value.toLowerCase();
          t.ids.add(id);
          final g = await _group(id);
          if (g == null) {
            if (strict) throw AgentException.notFound('unknown_group');
            t.conversations.add(id);
            continue;
          }
          t.groups[id] = g;
          t.conversations.add(id);
          if (g.spaceId != null) await _addParentSpace(g.spaceId!, t);
        case TargetKind.space:
          await _addSpace(value, t, strict: strict);
        case TargetKind.scope:
          final id = value.toLowerCase();
          t.ids.add(id);
          final s = await _space(id);
          if (s != null) {
            t.scopeIsSpace = true;
            t.spaces.add(id);
            t.spaceViews[id] = s;
            continue;
          }
          final g = await _group(id);
          if (g == null) {
            if (strict) throw AgentException.notFound('unknown_scope');
            continue;
          }
          t.groups[id] = g;
          t.conversations.add(id);
          if (g.spaceId != null) await _addParentSpace(g.spaceId!, t);
      }
    }
    // Handles named in management params are target ids too (audit only);
    // a param that is a target was recorded above.
    for (final key in const ['handle', 'bot']) {
      if (m.targets.any((x) => x.param == key)) continue;
      final v = params[key];
      if (v is String) t.ids.add(v.toUpperCase());
    }
  }

  /// The space of a named channel: its view for the management rules, but
  /// not a target of its own (see [_Touched.spaces]).
  Future<void> _addParentSpace(String spaceId, _Touched t) async {
    final id = spaceId.toLowerCase();
    if (!t.ids.contains(id)) t.ids.add(id);
    final s = await _space(id);
    if (s != null) t.spaceViews[id] = s;
  }

  Future<void> _addSpace(
    String spaceId,
    _Touched t, {
    required bool strict,
  }) async {
    final id = spaceId.toLowerCase();
    if (!t.ids.contains(id)) t.ids.add(id);
    final s = await _space(id);
    if (s == null) {
      if (strict) throw AgentException.notFound('unknown_space');
      return;
    }
    t.spaces.add(id);
    t.spaceViews[id] = s;
  }

  // -- Run scope ------------------------------------------------------------

  Future<void> _checkRun(
    AgentMethod m,
    Map<String, Object?> params,
    RunScope scope,
    _Touched t,
  ) async {
    if (!scope.agent) {
      // Left column: only the listed methods, only in the run's own
      // conversation (and its threads).
      if (!m.baseRun || m.needsAgent) {
        throw AgentException.forbidden(ForbiddenReason.outOfScope);
      }
      for (final c in t.conversations) {
        if (c != scope.conversationId) {
          throw AgentException.forbidden(ForbiddenReason.outOfScope);
        }
      }
      if (t.spaces.isNotEmpty) {
        // Only the canvas of the run's own channel's space (the bot gets it
        // as context anyway) is reachable without `agent`.
        final g = await _group(scope.conversationId);
        final ownSpace = g?.spaceId;
        final ok =
            m.name == 'canvas.get' &&
            t.spaces.length == 1 &&
            t.spaces.single == ownSpace;
        if (!ok) throw AgentException.forbidden(ForbiddenReason.outOfScope);
      }
      return;
    }
    // Right column: what the bot AND the initiator may reach.
    if (m.cls == MethodClass.manage) {
      final group = t.groups.values.isEmpty ? null : t.groups.values.first;
      final spaceId = t.spaces.isEmpty ? group?.spaceId : t.spaces.first;
      final space = spaceId == null
          ? null
          : (t.spaceViews[spaceId] ?? await _space(spaceId));
      // The member a removal or role change acts on: the rules compare its
      // role with the actor's (an admin never removes another admin).
      String? subject;
      final handle = params['handle'];
      if (handle is String &&
          (m.name == 'spaces.members.remove' ||
              m.name == 'spaces.members.setRole')) {
        subject = await backend.identityOfHandle(handle.toUpperCase());
      }
      final target = ManageTarget(
        space: space,
        group: group,
        scopeIsSpace: t.scopeIsSpace,
        subjectId: subject,
        params: params,
      );
      if (!mayManage(m.name, scope.initiatorId, target: target)) {
        throw AgentException.forbidden(ForbiddenReason.initiatorNotAllowed);
      }
      if (!mayManage(m.name, backend.selfId, target: target, isBot: true)) {
        throw AgentException.forbidden('bot_not_allowed');
      }
      return;
    }
    for (final c in t.conversations) {
      if (!await _reaches(scope, c, write: m.cls.mutating)) {
        throw AgentException.forbidden(ForbiddenReason.outOfScope);
      }
    }
    for (final s in t.spaces) {
      final view = t.spaceViews[s] ?? await _space(s);
      if (view == null || !view.isMember(scope.initiatorId)) {
        throw AgentException.forbidden(ForbiddenReason.outOfScope);
      }
    }
  }

  /// Audience and data rule for a run with `agent` (section 2.3): a group
  /// only when the initiator is a current member; a 1:1 only with the
  /// initiator, or (writing, `AGENT_DM=contacts`) with a contact.
  Future<bool> _reaches(
    RunScope scope,
    String conversation, {
    required bool write,
  }) async {
    final c = conversation.toLowerCase();
    GroupView? g;
    try {
      g = await _group(c);
    } catch (_) {
      return false;
    }
    if (g != null) return g.isMember(scope.initiatorId);
    if (c == scope.initiatorId) return true;
    if (write && config.dm == DmMode.contacts) {
      try {
        return await backend.isContact(c);
      } catch (_) {
        return false;
      }
    }
    return false;
  }

  bool _needsConfirmation(AgentMethod m, RunScope scope, _Touched t) {
    if (!m.cls.mutating) return false;
    if (config.confirm == ConfirmMode.never) return false;
    if (config.confirm == ConfirmMode.untrusted && !scope.untrustedContext) {
      return false;
    }
    // Answering in the run's own conversation is never paused.
    final answering =
        m.cls == MethodClass.write &&
        t.spaces.isEmpty &&
        t.conversations.every((c) => c == scope.conversationId);
    return !answering;
  }

  /// Sensitive forms (section 2.2, bot forms F5): never to a group; to a
  /// person from a run only when that person holds scope `secrets`.
  Future<void> _checkForm(
    Map<String, Object?> params,
    RunScope? scope,
    _Touched t,
  ) async {
    final form = FormRequest.tryParse(params['form']);
    if (form == null) {
      throw AgentException.invalidParams('invalid_form');
    }
    if (!form.sensitive) return;
    if (t.groups.isNotEmpty) {
      throw AgentException.forbidden('sensitive_form_in_group');
    }
    if (scope == null) return;
    final target = t.conversations.isEmpty ? null : t.conversations.first;
    if (target == null) {
      throw AgentException.forbidden(ForbiddenReason.outOfScope);
    }
    final scopes = await backend.scopesOf(target, target);
    if (!scopes.contains(BotScope.secrets)) {
      throw AgentException.forbidden(ForbiddenReason.outOfScope);
    }
  }

  // -- Files ----------------------------------------------------------------

  Uint8List _fileBytes(Map<String, Object?> params, {required bool operator}) {
    final content = params['contentBase64'] as String?;
    final path = params['path'] as String?;
    if ((content == null) == (path == null)) {
      throw AgentException.invalidParams(
        'invalid_params',
        'exactly one of contentBase64 and path',
      );
    }
    if (content != null) {
      if (params['filename'] == null) {
        throw AgentException.invalidParams(
          'invalid_params',
          'filename is required',
        );
      }
      // Cheap size check before decoding a huge string.
      if (content.length > (config.maxFileBytes + 2) * 4 ~/ 3 + 4) {
        throw AgentException.invalidParams('file_too_large', {
          'max': config.maxFileBytes,
        });
      }
      final Uint8List bytes;
      try {
        bytes = base64Decode(content);
      } on FormatException {
        throw AgentException.invalidParams('invalid_base64');
      }
      if (bytes.length > config.maxFileBytes) {
        throw AgentException.invalidParams('file_too_large', {
          'max': config.maxFileBytes,
        });
      }
      return bytes;
    }
    if (!operator) throw AgentException.invalidParams('path_not_allowed');
    return readOperatorFile(
      path!,
      root: config.fileRoot,
      maxBytes: config.maxFileBytes,
    );
  }

  // -- Execution ------------------------------------------------------------

  Future<Object?> _perform(
    AgentMethod m,
    Map<String, Object?> params,
    AgentToken token,
    InvokeContext context,
  ) async {
    switch (m.name) {
      case 'messages.list':
        return _list(params);
      case 'search.query':
        return _search(params, token);
      case 'events.poll':
        return _poll(params, token);
      case 'events.ack':
        events.ack(params['cursor'] as String, token.kind.name);
        return <String, Object?>{};
    }
    return backend.invoke(m.name, params, context);
  }

  HistoryStore _history() =>
      history ?? (throw AgentException.notFound('history_off'));

  Future<Object?> _list(Map<String, Object?> params) async {
    final h = _history();
    final t = _Touched();
    final conv = await _conversationRef(params['conversation'] as String, t);
    final page = await h.list(
      conv,
      threadRoot: params['threadRoot'] as String?,
      before: params['before'] as String?,
      limit: params['limit'] as int? ?? 50,
    );
    return {
      'messages': [for (final r in page.messages) messageJson(r)],
      'next': page.next,
    };
  }

  /// The Message shape of section 3.2.
  static Map<String, Object?> messageJson(HistoryRecord r) => {
    'messageId': r.messageId,
    'conversation': r.conversation,
    'threadRoot': r.threadRoot,
    'sender': {
      'deviceId': r.senderId,
      'handle': r.senderHandle,
      'displayName': r.senderName,
      'isBot': r.senderIsBot,
    },
    'createdAt': r.createdAt.toUtc().toIso8601String(),
    'kind': r.kind,
    'text': r.deleted ? null : r.text,
    'replyTo': r.replyTo,
    'mentions': r.mentions,
    'file': r.file == null
        ? null
        : {
            'name': r.file!['name'],
            'size': r.file!['size'],
            'mime': r.file!['mime'],
          },
    'edited': r.edited,
    'deleted': r.deleted,
  };

  Future<Object?> _search(Map<String, Object?> params, AgentToken token) async {
    final h = _history();
    final source = backend;
    if (source is! SearchDirectorySource) {
      throw AgentException.notFound('history_off');
    }
    final directory = await (source as SearchDirectorySource).searchDirectory();
    final query = SearchQuery.parse(params['query'] as String, now: _now());
    final scope = token.scope;
    final limit = params['limit'] as int? ?? 50;
    final result = await MessageSearch(source: h, directory: directory).run(
      query,
      // Without `agent` the search is forced to the run's conversation:
      // hits elsewhere do not exist for the token.
      scope: scope != null && !scope.agent
          ? SearchScope(conversationId: scope.conversationId)
          : null,
      limit: limit,
    );
    final hits = <Map<String, Object?>>[];
    for (final hit in result.hits) {
      // Per hit, at delivery (section 2.3).
      if (scope != null &&
          !await _reaches(scope, hit.conversationId, write: false)) {
        continue;
      }
      final r = await h.get(hit.messageId);
      hits.add({
        'messageId': hit.messageId,
        'conversation': hit.conversationId,
        'spaceId': directory.conversations[hit.conversationId]?.spaceId,
        'threadRoot': hit.threadRootId,
        'sender': {
          'deviceId': hit.senderId,
          'handle': r?.senderHandle,
          'displayName': r?.senderName,
          'isBot': r?.senderIsBot ?? false,
        },
        'createdAt': hit.createdAt.toUtc().toIso8601String(),
        'snippet': hit.snippet.text,
      });
    }
    return {
      'hits': hits,
      'truncated': result.truncated,
      'problems': [for (final p in result.problems) p.kind.name],
    };
  }

  // -- Events ---------------------------------------------------------------

  Map<String, Object?> _eventJson(StoredEvent s) => {
    'cursor': events.cursorOf(s.seq),
    'type': s.event.type,
    'at': s.event.at.toIso8601String(),
    'conversation': ?s.event.conversation,
    'threadRoot': ?s.event.threadRoot,
    ...s.event.payload,
  };

  /// Whether [token] may receive [e] NOW (checked at delivery).
  Future<bool> _visible(
    AgentEvent e,
    AgentToken token, {
    Set<String>? types,
    String? conversation,
  }) async {
    if (types != null && !types.contains(e.type)) return false;
    if (conversation != null && e.conversation?.toLowerCase() != conversation) {
      return false;
    }
    final scope = token.scope;
    if (scope == null) return true;
    final conv = e.conversation?.toLowerCase();
    if (!scope.agent) return conv != null && conv == scope.conversationId;
    if (conv != null) return _reaches(scope, conv, write: false);
    final spaceId = e.spaceId;
    if (spaceId == null) return false;
    try {
      final view = await _space(spaceId);
      if (view == null || !view.isMember(scope.initiatorId)) return false;
      // A `SpaceChanged` about one channel (its canvas, name, key) carries
      // that channel's id. Space membership is not enough for a private
      // channel: its id alone tells a non-member it exists. A channel whose
      // visibility cannot be established is suppressed (fail closed).
      final scopeId = e.payload['scopeId'];
      if (scopeId is String && scopeId.toLowerCase() != spaceId.toLowerCase()) {
        return _channelVisible(scope, view, scopeId);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Whether [groupId], a channel of [space], is visible to the initiator
  /// of [scope]: an open channel to every space member, a private one only
  /// to its members (arch-spaces-channels.md). Unknown = not visible.
  Future<bool> _channelVisible(
    RunScope scope,
    SpaceView space,
    String groupId,
  ) async {
    final id = groupId.toLowerCase();
    String? visibility;
    for (final e in space.channels.entries) {
      if (e.key.toLowerCase() == id) visibility = e.value;
    }
    if (visibility == null) return false;
    return _rowVisible(scope, id, visibility);
  }

  /// [_channelVisible] for a ChannelRow: anything but `open` needs the
  /// initiator in the channel.
  Future<bool> _rowVisible(
    RunScope scope,
    String groupId,
    Object? visibility,
  ) async =>
      visibility == 'open' || await _isMember(scope.initiatorId, groupId);

  Future<({Set<String>? types, String? conversation})> _eventFilter(
    Map<String, Object?> params,
  ) async {
    final types = (params['types'] as List?)?.cast<String>().toSet();
    final conv = params['conversation'] as String?;
    String? id;
    if (conv != null) {
      id = _handle.hasMatch(conv)
          ? (await backend.identityOfHandle(conv.toUpperCase()))?.toLowerCase()
          : conv.toLowerCase();
      if (id == null) throw AgentException.notFound('unknown_handle');
    }
    return (types: types, conversation: id);
  }

  Future<Object?> _poll(Map<String, Object?> params, AgentToken token) async {
    final filter = await _eventFilter(params);
    final limit = params['limit'] as int? ?? 50;
    final wait = Duration(milliseconds: params['waitMs'] as int? ?? 0);
    final deadline = _now().add(wait);
    var after = events.start(params['cursor'] as String?, token.kind.name);
    while (true) {
      if (!tokens.alive(token.digest)) throw AgentException.unauthorized();
      final out = <Map<String, Object?>>[];
      var last = after;
      for (final s in events.after(after).toList()) {
        if (out.length >= limit) break;
        last = s.seq;
        if (await _visible(
          s.event,
          token,
          types: filter.types,
          conversation: filter.conversation,
        )) {
          out.add(_eventJson(s));
        }
      }
      // The token may have died while the filter looked things up.
      if (!tokens.alive(token.digest)) throw AgentException.unauthorized();
      final remaining = deadline.difference(_now());
      if (out.isNotEmpty || remaining <= Duration.zero) {
        return {'events': out, 'cursor': events.cursorOf(last)};
      }
      after = last;
      await _waitForEvent(token.digest, remaining);
    }
  }

  Future<void> _waitForEvent(String digest, Duration max) {
    final done = Completer<void>();
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    final subs = [
      events.added.listen((_) => finish()),
      tokens.revoked.where((d) => d == digest).listen((_) => finish()),
    ];
    final timer = Timer(max, finish);
    return done.future.whenComplete(() {
      timer.cancel();
      for (final s in subs) {
        s.cancel();
      }
    });
  }

  /// `events.subscribe` (socket only): the stream of event objects until
  /// the token dies (then an [AgentException] `unauthorized` closes it) or
  /// the listener cancels.
  Stream<Map<String, Object?>> subscribe(
    Map<String, Object?> params,
    AgentToken token,
  ) async* {
    final m = agentMethodsByName['events.subscribe']!;
    final problem = m.params.check(params);
    if (problem != null) {
      throw AgentException.invalidParams('invalid_params', problem);
    }
    if (!config.allow.allows(m.name)) {
      throw AgentException.forbidden(ForbiddenReason.methodNotAllowed);
    }
    final filter = await _eventFilter(params);
    var after = events.start(params['cursor'] as String?, token.kind.name);
    while (true) {
      if (!tokens.alive(token.digest)) throw AgentException.unauthorized();
      for (final s in events.after(after).toList()) {
        after = s.seq;
        if (await _visible(
          s.event,
          token,
          types: filter.types,
          conversation: filter.conversation,
        )) {
          if (!tokens.alive(token.digest)) throw AgentException.unauthorized();
          yield _eventJson(s);
        }
      }
      await _waitForEvent(token.digest, const Duration(minutes: 5));
    }
  }

  // -- Result filtering for run tokens --------------------------------------

  Future<Object?> _filterResult(
    AgentMethod m,
    Object? result,
    RunScope scope,
  ) async {
    if (!scope.agent) return result;
    switch (m.name) {
      case 'spaces.join':
        // The bot may already be in the space and in private channels of
        // it: the join answer lists the BOT's channels. The initiator gets
        // only what `spaces.get` would show them (nothing when they are
        // not a member of the space themselves).
        final r = (result as Map).cast<String, Object?>();
        invalidate(); // the join changed the roster
        final view = await _space(r['spaceId'] as String);
        if (view == null || !view.isMember(scope.initiatorId)) {
          return {...r, 'channels': const <Object?>[]};
        }
        return {...r, 'channels': await _visibleRows(r['channels'], scope)};
      case 'spaces.list':
        final out = <Object?>[];
        for (final row in (result as List? ?? const [])) {
          final r = (row as Map).cast<String, Object?>();
          final view = await _space(r['spaceId'] as String);
          if (view == null || !view.isMember(scope.initiatorId)) continue;
          // The bot's count includes private channels the initiator is not
          // in; the number alone would tell that they exist.
          var count = 0;
          for (final g in view.channels.keys) {
            if (await _channelVisible(scope, view, g)) count++;
          }
          out.add({...r, 'channelCount': count});
        }
        return out;
      case 'spaces.get':
        // The nested ChannelRows get the same per-initiator filter as
        // channels.list: a space member must not read a private channel's
        // id, name or roster through a bot that is in it.
        final r = (result as Map).cast<String, Object?>();
        return {...r, 'channels': await _visibleRows(r['channels'], scope)};
      case 'channels.list':
        return _visibleRows(result, scope);
    }
    return result;
  }

  Future<List<Object?>> _visibleRows(Object? rows, RunScope scope) async {
    final out = <Object?>[];
    for (final row in (rows as List? ?? const [])) {
      final r = row as Map;
      if (await _rowVisible(scope, r['groupId'] as String, r['visibility'])) {
        out.add(row);
      }
    }
    return out;
  }

  // -- Audit ----------------------------------------------------------------

  Future<void> _audit(
    AgentToken token,
    String method,
    List<String> targets,
    String result,
  ) => audit.write(
    AuditEntry(
      at: _now(),
      tokenKind: token.kind.name,
      runId: token.runId,
      method: method,
      targets: List.of(targets),
      result: result,
    ),
  );

  Future<void> _auditRefusal(
    AgentToken? token,
    String method,
    List<String> targets,
    String result,
  ) => audit.write(
    AuditEntry(
      at: _now(),
      tokenKind: token?.kind.name ?? 'none',
      runId: token?.runId,
      method: method.length > 64 ? method.substring(0, 64) : method,
      targets: targets,
      result: result,
    ),
  );

  Future<void> close() async {
    await _backendEvents.cancel();
    await _groupChanges.cancel();
    await _revokedSub.cancel();
  }
}

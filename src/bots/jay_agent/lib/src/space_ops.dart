// ---------------------------------------------------------------------------
// space_ops.dart - spaces, channels, invites and canvases for the daemon
// ---------------------------------------------------------------------------
// Contract: arch-agent-api.md 3.1 (rows spaces.*, channels.*, canvas.*),
// arch-spaces-channels.md (flows), arch-canvas-search-ask.md 1.
//
// [SpaceOps] is the narrow surface the backend needs, as JSON shapes of
// section 3.2. [ServiceSpaceOps] runs it on the SAME calltype_core code the
// app uses (SpaceService for keys, members, channels and invites; the space
// API; the canvas reader and sealer), with the bot's encrypted key store.
// Tests drive the daemon with a scripted [SpaceOps]; SpaceService itself is
// covered by the calltype_core tests.
// ---------------------------------------------------------------------------

import 'dart:async';

import 'package:calltype_bot/calltype_bot.dart' show CallTypeBot;
import 'package:calltype_core/crypto/space_crypto.dart' show SpaceBlobKind;
import 'package:calltype_core/messaging/canvas.dart' show CanvasContent;
import 'package:calltype_core/messaging/space_state.dart';
import 'package:calltype_core/spaces/space_api.dart';
import 'package:calltype_core/spaces/space_service.dart';

import 'backend.dart';
import 'errors.dart';

/// Space operations as JSON shapes of section 3.2.
abstract interface class SpaceOps {
  Future<List<Map<String, Object?>>> list();
  Future<Map<String, Object?>> get(String spaceId);

  /// Roles and rules of [spaceId] for the run-scope check; null when the
  /// bot is not in it.
  Future<SpaceView?> view(String spaceId);
  Future<({String spaceId, String defaultChannelId})> create({
    required String name,
    String? description,
    String? emoji,
    String? defaultChannelName,
  });
  Future<void> update(
    String spaceId, {
    String? name,
    String? description,
    String? emoji,
    List<({String id, String name})>? categories,
    List<String>? order,
    Map<String, Object?>? settings,
  });
  Future<void> delete(String spaceId);
  Future<void> leave(String spaceId);
  Future<void> setRole(String spaceId, String identityId, String role);
  Future<void> setDefaultChannel(String spaceId, String groupId);
  Future<Map<String, Object?>> addMember(String spaceId, String identityId);
  Future<void> removeMember(String spaceId, String identityId);
  Future<({String inviteId, String link})> createInvite(
    String spaceId, {
    DateTime? expiresAt,
    int? maxUses,
    bool allowBots = false,
  });
  Future<List<Map<String, Object?>>> invites(String spaceId);
  Future<void> revokeInvite(String spaceId, String inviteId);
  Future<({String spaceId, List<Map<String, Object?>> channels})> join(
    String link,
  );
  Future<Map<String, Object?>> moveGroup(String groupId, String spaceId);
  Future<List<Map<String, Object?>>> channels(String spaceId);
  Future<String> createChannel(
    String spaceId, {
    required String name,
    required String visibility,
    List<String> memberIds,
    List<String> botIds,
    String? category,
  });
  Future<void> updateChannel(
    String groupId, {
    String? name,
    String? description,
    bool? archived,
    String? category,
    bool clearCategory,
  });
  Future<void> setVisibility(String groupId, String visibility);
  Future<void> deleteChannel(String groupId);

  /// The space of channel [groupId], or null for a standalone group.
  Future<String?> spaceOfGroup(String groupId);

  /// The verified canvas of [scopeId] (Canvas shape), or null.
  Future<Map<String, Object?>?> canvas(String scopeId);
  Future<({String result, int? version})> setCanvas(
    String scopeId,
    String text, {
    String? summary,
  });
}

/// Maps calltype_core space errors to agent errors.
AgentException spaceError(Object e) {
  if (e is AgentException) return e;
  if (e is SpaceApiException) {
    return AgentException.fromStatus(e.status, e.code);
  }
  if (e is SpaceServiceException) {
    final cause = e.cause;
    if (cause is SpaceApiException) {
      return AgentException.fromStatus(cause.status, cause.code);
    }
    return switch (e.code) {
      'not_allowed' => AgentException.forbidden('not_allowed'),
      'missing_key' || 'conflict' => AgentException.conflict(e.code),
      'invalid_state' => AgentException.invalidParams('invalid_state'),
      _ => AgentException(AgentErrorCode.serverError, e.code),
    };
  }
  return AgentException(AgentErrorCode.serverError);
}

/// [SpaceOps] on the bot's SpaceService.
class ServiceSpaceOps implements SpaceOps {
  ServiceSpaceOps(this.bot);

  final CallTypeBot bot;

  SpaceService get _s => bot.spaceService;
  SpaceApi get _api => bot.spaceApi;

  /// Links of invites created by this process (`Invite.link` is shown only
  /// to the agent that created the invite; secrets are not read back).
  final _links = <String, String>{};

  Future<T> _wrap<T>(Future<T> Function() f) async {
    try {
      return await f();
    } on AgentException {
      rethrow;
    } on SpaceApiException catch (e) {
      throw spaceError(e);
    } on SpaceServiceException catch (e) {
      throw spaceError(e);
    }
  }

  static Map<String, Object?> _member(SpaceMemberDto m) => {
    'deviceId': m.deviceId.toLowerCase(),
    'handle': m.userHandle,
    'displayName': m.displayName,
    'isBot': m.isBot,
    'role': m.role,
    'joinedAt': m.joinedAt?.toUtc().toIso8601String(),
  };

  @override
  Future<List<Map<String, Object?>>> list() => _wrap(() async {
    final out = <Map<String, Object?>>[];
    for (final s in await _api.listSpaces()) {
      final state = await _s.spaceState(s.spaceId);
      out.add({
        'spaceId': s.spaceId,
        'name': state?.name,
        'emoji': state?.emoji,
        'role': s.role,
        'channelCount': (await _s.channels(s.spaceId)).length,
        'memberCount': s.memberCount,
        'keyState': (await _s.keyState(s.spaceId)).name,
      });
    }
    return out;
  });

  Future<List<Map<String, Object?>>> _channelRows(
    SpaceDto dto,
    SpaceState? state,
  ) async {
    final names = {
      for (final c in await _s.channels(dto.spaceId)) c.groupId: c.name,
    };
    final categoryOf = {
      for (final o in state?.order ?? const <SpaceOrderEntry>[])
        o.id: o.category,
    };
    final categoryNames = {
      for (final c in state?.categories ?? const <SpaceCategory>[])
        c.id: c.name,
    };
    final rows = <Map<String, Object?>>[];
    for (final c in dto.channels) {
      // Bots of a channel are visible to every member (a Buzz bug was bots
      // missing for some members): from the roster the bot can read.
      final bots = <String>[];
      if (c.isMember) {
        try {
          final info = await bot.group(c.groupId);
          for (final m in info.members) {
            if (m.isBot && m.handle != null) bots.add(m.handle!);
          }
        } catch (_) {
          // Unknown roster: no bot list rather than a wrong one.
        }
      }
      rows.add({
        'groupId': c.groupId,
        'spaceId': dto.spaceId,
        'name': names[c.groupId],
        'description': null,
        'visibility': c.visibility,
        'archived': c.archived,
        'isMember': c.isMember,
        'category': categoryNames[categoryOf[c.groupId]],
        'memberCount': c.memberCount,
        'bots': bots,
        'isDefault': c.groupId == dto.defaultChannelId,
      });
    }
    return rows;
  }

  @override
  Future<Map<String, Object?>> get(String spaceId) => _wrap(() async {
    await _s.refresh(spaceId);
    final dto = await _api.getSpace(spaceId);
    final state = await _s.spaceState(spaceId);
    return {
      'spaceId': dto.spaceId,
      'name': state?.name,
      'description': state?.description,
      'emoji': state?.emoji,
      'role': dto.role,
      'settings': {
        'membersCanCreateChannels': dto.settings.membersCanCreateChannels,
        'membersCanInvite': dto.settings.membersCanInvite,
        'canvasEdit': dto.settings.canvasEdit,
        'botsEditCanvas': dto.settings.botsEditCanvas,
      },
      'categories': [
        for (final c in state?.categories ?? const <SpaceCategory>[])
          {'id': c.id, 'name': c.name},
      ],
      'members': [for (final m in dto.members) _member(m)],
      'channels': await _channelRows(dto, state),
      'rekeyPending': dto.rekeyPending,
    };
  });

  @override
  Future<SpaceView?> view(String spaceId) async {
    final SpaceDto dto;
    try {
      dto = await _api.getSpace(spaceId);
    } on SpaceApiException catch (e) {
      if (e.status == 404 || e.status == 403) return null;
      rethrow;
    }
    return SpaceView(
      spaceId: dto.spaceId,
      roles: {for (final m in dto.members) m.deviceId.toLowerCase(): m.role},
      bots: {
        for (final m in dto.members)
          if (m.isBot) m.deviceId.toLowerCase(),
      },
      rules: SpaceRules(
        membersCanCreateChannels: dto.settings.membersCanCreateChannels,
        membersCanInvite: dto.settings.membersCanInvite,
        canvasEdit: dto.settings.canvasEdit,
        botsEditCanvas: dto.settings.botsEditCanvas,
      ),
      channels: {for (final c in dto.channels) c.groupId: c.visibility},
    );
  }

  @override
  Future<({String spaceId, String defaultChannelId})> create({
    required String name,
    String? description,
    String? emoji,
    String? defaultChannelName,
  }) => _wrap(() async {
    final spaceId = await _s.create(
      name: name,
      description: description ?? '',
      emoji: emoji,
      defaultChannelName: defaultChannelName ?? 'general',
    );
    final row = await _s.localSpace(spaceId);
    return (spaceId: spaceId, defaultChannelId: row?.defaultChannelId ?? '');
  });

  @override
  Future<void> update(
    String spaceId, {
    String? name,
    String? description,
    String? emoji,
    List<({String id, String name})>? categories,
    List<String>? order,
    Map<String, Object?>? settings,
  }) => _wrap(() async {
    if (name != null ||
        description != null ||
        emoji != null ||
        categories != null ||
        order != null) {
      await _s.setState(spaceId, (c) {
        final placed = {for (final o in c.order) o.id: o.category};
        return SpaceState(
          name: name ?? c.name,
          description: description ?? c.description,
          emoji: emoji ?? c.emoji,
          categories: categories == null
              ? c.categories
              : [
                  for (final k in categories)
                    SpaceCategory(id: k.id, name: k.name),
                ],
          order: order == null
              ? c.order
              : [
                  for (final id in order)
                    SpaceOrderEntry(id: id, category: placed[id]),
                ],
        );
      });
    }
    if (settings != null && settings.isNotEmpty) {
      await _api.patchSpace(
        spaceId,
        membersCanCreateChannels: settings['membersCanCreateChannels'] as bool?,
        membersCanInvite: settings['membersCanInvite'] as bool?,
        canvasEdit: settings['canvasEdit'] as String?,
        botsEditCanvas: settings['botsEditCanvas'] as bool?,
      );
    }
  });

  @override
  Future<void> delete(String spaceId) => _wrap(() => _api.deleteSpace(spaceId));

  @override
  Future<void> leave(String spaceId) => _wrap(() => _s.leave(spaceId));

  @override
  Future<void> setRole(String spaceId, String identityId, String role) =>
      _wrap(() => _api.setRole(spaceId, identityId, role));

  @override
  Future<void> setDefaultChannel(String spaceId, String groupId) =>
      _wrap(() => _api.setDefaultChannel(spaceId, groupId));

  @override
  Future<Map<String, Object?>> addMember(String spaceId, String identityId) =>
      _wrap(() async {
        await _s.addMember(spaceId, identityId);
        final dto = await _api.getSpace(spaceId);
        final m = dto.members.where(
          (m) => m.deviceId.toLowerCase() == identityId.toLowerCase(),
        );
        if (m.isEmpty) throw AgentException.notFound('member_not_added');
        return _member(m.first);
      });

  @override
  Future<void> removeMember(String spaceId, String identityId) =>
      _wrap(() => _s.removeMember(spaceId, identityId));

  @override
  Future<({String inviteId, String link})> createInvite(
    String spaceId, {
    DateTime? expiresAt,
    int? maxUses,
    bool allowBots = false,
  }) => _wrap(() async {
    final link = await _s.createInvite(
      spaceId,
      expiresAt: expiresAt,
      maxUses: maxUses,
      allowBots: allowBots,
    );
    _links[link.inviteId] = link.toUri();
    return (inviteId: link.inviteId, link: link.toUri());
  });

  @override
  Future<List<Map<String, Object?>>> invites(String spaceId) => _wrap(
    () async => [
      for (final i in await _api.listInvites(spaceId))
        {
          'inviteId': i.inviteId,
          'createdBy': i.createdBy,
          'createdAt': i.createdAt?.toUtc().toIso8601String(),
          'expiresAt': i.expiresAt?.toUtc().toIso8601String(),
          'maxUses': i.maxUses,
          'uses': i.uses,
          'revoked': i.revoked,
          'allowBots': i.allowBots,
          'stale': i.stale,
          'link': _links[i.inviteId],
        },
    ],
  );

  @override
  Future<void> revokeInvite(String spaceId, String inviteId) =>
      _wrap(() => _api.revokeInvite(spaceId, inviteId));

  @override
  Future<({String spaceId, List<Map<String, Object?>> channels})> join(
    String link,
  ) => _wrap(() async {
    final r = await _s.joinByLink(link);
    return (
      spaceId: r.spaceId,
      channels: [
        for (final c in r.channels)
          {
            'groupId': c.groupId,
            'spaceId': r.spaceId,
            'name': c.name,
            'visibility': c.visibility,
            'archived': c.archived,
            'isMember': true,
            'memberCount': 0,
            'bots': const <String>[],
            'isDefault': false,
          },
      ],
    );
  });

  @override
  Future<Map<String, Object?>> moveGroup(String groupId, String spaceId) =>
      // calltype_core has no client flow for A13 yet (a new channel key and
      // a sealed state for the moved group); the daemon refuses honestly.
      Future.error(AgentException(AgentErrorCode.serverError, 'not_supported'));

  @override
  Future<List<Map<String, Object?>>> channels(String spaceId) =>
      _wrap(() async {
        final dto = await _api.getSpace(spaceId);
        return _channelRows(dto, await _s.spaceState(spaceId));
      });

  Future<void> _placeInCategory(
    String spaceId,
    String groupId,
    String? category,
  ) => _s.setState(spaceId, (c) {
    String? categoryId;
    if (category != null) {
      final match = c.categories.where((k) => k.name == category);
      categoryId = match.isEmpty ? null : match.first.id;
      if (categoryId == null) throw AgentException.notFound('unknown_category');
    }
    return SpaceState(
      name: c.name,
      description: c.description,
      emoji: c.emoji,
      categories: c.categories,
      order: [
        for (final o in c.order)
          if (o.id != groupId) o,
        SpaceOrderEntry(id: groupId, category: categoryId),
      ],
    );
  });

  @override
  Future<String> createChannel(
    String spaceId, {
    required String name,
    required String visibility,
    List<String> memberIds = const [],
    List<String> botIds = const [],
    String? category,
  }) => _wrap(() async {
    final groupId = await _s.createChannel(
      spaceId,
      name: name,
      visibility: visibility,
      memberIds: memberIds,
      botIds: botIds,
    );
    if (category != null) await _placeInCategory(spaceId, groupId, category);
    return groupId;
  });

  Future<String> _spaceOrThrow(String groupId) async =>
      await spaceOfGroup(groupId) ??
      (throw AgentException.notFound('not_a_channel'));

  @override
  Future<void> updateChannel(
    String groupId, {
    String? name,
    String? description,
    bool? archived,
    String? category,
    bool clearCategory = false,
  }) => _wrap(() async {
    final spaceId = await _spaceOrThrow(groupId);
    if (name != null || description != null) {
      await _s.setChannelState(
        spaceId,
        groupId,
        (c) => ChannelState(
          name: name ?? c.name,
          description: description ?? c.description,
        ),
      );
    }
    if (archived != null) {
      await _api.setChannelArchived(spaceId, groupId, archived: archived);
    }
    if (category != null || clearCategory) {
      await _placeInCategory(spaceId, groupId, category);
    }
  });

  @override
  Future<void> setVisibility(String groupId, String visibility) =>
      _wrap(() async {
        final spaceId = await _spaceOrThrow(groupId);
        final r = await _s.setVisibility(spaceId, groupId, visibility);
        if (r == RotationResult.busy) {
          throw AgentException.conflict('rekey_in_progress');
        }
      });

  @override
  Future<void> deleteChannel(String groupId) => _wrap(() async {
    final spaceId = await _spaceOrThrow(groupId);
    await _api.deleteChannel(spaceId, groupId);
  });

  @override
  Future<String?> spaceOfGroup(String groupId) => bot.spaceOfGroup(groupId);

  Future<String?> _spaceOfScope(String scopeId) async =>
      await _s.localSpace(scopeId) != null
      ? scopeId
      : await spaceOfGroup(scopeId);

  @override
  Future<Map<String, Object?>?> canvas(String scopeId) => _wrap(() async {
    final spaceId = await _spaceOfScope(scopeId);
    if (spaceId == null) return null;
    final result = await bot.canvasReader.refresh(spaceId, scopeId);
    final c = result.canvas;
    if (c == null) return null;
    return {
      'scopeId': scopeId,
      'text': c.text,
      'version': c.version,
      'editor': c.content.editor,
      'editedAt': DateTime.fromMillisecondsSinceEpoch(
        c.content.editedAt,
        isUtc: true,
      ).toIso8601String(),
      'truncated': false,
    };
  });

  @override
  Future<({String result, int? version})> setCanvas(
    String scopeId,
    String text, {
    String? summary,
  }) => _wrap(() async {
    final spaceId =
        await _spaceOfScope(scopeId) ??
        (throw AgentException.notFound('unknown_scope'));
    final current = (await bot.canvasReader.refresh(spaceId, scopeId)).canvas;
    final base = current?.version ?? 0;
    final content = CanvasContent(
      text: text,
      editedAt: DateTime.now().millisecondsSinceEpoch,
      editor: bot.deviceId.toLowerCase(),
      summary: summary,
    );
    final sealed = await _s.sealScopeBlob(
      spaceId: spaceId,
      scopeId: scopeId,
      kind: SpaceBlobKind.canvas,
      version: base + 1,
      content: content.toJson(),
    );
    final written = await _api.putBlob(
      spaceId,
      scopeId,
      SpaceBlobKind.canvas,
      baseVersion: base,
      keyEpoch: sealed.keyEpoch,
      ciphertext: sealed.ciphertext,
    );
    return (result: 'published', version: written.version);
  });
}

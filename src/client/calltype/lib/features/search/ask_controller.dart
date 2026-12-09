// ---------------------------------------------------------------------------
// ask_controller.dart - app state of `ask:` (S19)
// ---------------------------------------------------------------------------
// Contract: arch-canvas-search-ask.md sections 3.1 (flow) and 3.4 (data for
// the UI); ui.md section 6. The excerpt budget, the boundaries and the
// send-time pass live in calltype_core (ask_builder.dart); this class keeps
// the review state, the default ask bot and the send.
//
// WHY nothing is sent before [AskController.confirm]: the excerpt holds
// other people's messages. The review shows the actual lines, and the
// confirmation is required whenever the excerpt is not empty (there is no
// "do not ask again"). Confirm re-runs every exclusion on the database of
// that moment and sends exactly the confirmed lines minus those drops.
// ---------------------------------------------------------------------------

import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/bot_dtos.dart';
import 'package:calltype_core/search/ask_builder.dart';
import 'package:calltype_core/search/message_search.dart';
import 'package:calltype_core/search/search_query.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';

import 'message_search.dart' show appHasLink;

/// `BackupState` key of the default ask bot (value = bot identity id).
const askBotSettingKey = 'ask-bot';

enum AskStatus {
  /// Nothing prepared.
  idle,

  /// No `@bot` in the query and no default ask bot: the user must pick.
  needsBot,

  /// The query could not be used ([AskController.problem]).
  invalid,

  /// Building the preview.
  preparing,

  /// The preview is ready for review and confirmation.
  review,

  /// Confirmed, sending.
  sending,

  /// Sent to the bot's 1:1 chat ([AskController.sent]).
  sent,

  /// The send failed; [AskController.confirm] may be retried.
  failed,
}

/// [AskRoster] over `GET /groups/{id}/members` (channels are groups too):
/// the bot's member row and its `joinedAt`. Cached per controller.
class ApiAskRoster implements AskRoster {
  ApiAskRoster(this._api);

  final ApiClient _api;
  final _cache = <String, List<GroupMemberInfo>>{};

  void refresh() => _cache.clear();

  Future<bool> canReadNow(String conversationId) async {
    try {
      // The group endpoint authorizes the caller, including for private
      // channels whose conversation row remains after access is removed.
      await _api.getGroupMemberInfos(conversationId);
      return true;
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status == 403 || status == 404) return false;
      rethrow;
    }
  }

  @override
  Future<AskMembership> botMembership(
    String conversationId,
    String botId,
  ) async {
    final members = _cache[conversationId] ??= await _api.getGroupMemberInfos(
      conversationId,
    );
    for (final m in members) {
      if (m.deviceId.toLowerCase() == botId.toLowerCase()) {
        return AskMembership(member: true, joinedAt: m.joinedAt);
      }
    }
    return AskMembership.none;
  }
}

/// Sends the finalized ask into the bot's 1:1 chat (the app wires it to a
/// ChatController of that conversation: `sendAsk`).
typedef AskSend = Future<void> Function(AskOutgoing ask);

class AskController extends ChangeNotifier {
  AskController({
    required AppDatabase database,
    required this.selfIdentityId,
    required AskRoster roster,
    required AskSend send,
    this.selfNames = const [],
    Future<BotRunDataNote?> Function(String botId)? dataNoteOf,
    DateTime Function()? now,
  }) : _db = database,
       _roster = roster,
       _send = send,
       _dataNoteOf = dataNoteOf,
       _now = now ?? DateTime.now;

  final AppDatabase _db;
  final String selfIdentityId;
  final List<String> selfNames;
  final AskRoster _roster;
  final AskSend _send;
  final Future<BotRunDataNote?> Function(String botId)? _dataNoteOf;
  final DateTime Function() _now;

  AskStatus _status = AskStatus.idle;
  AskPreview? _preview;
  SearchProblemKind? _problem;
  AskOutgoing? _sent;
  String? _input;
  SearchScope? _scope;
  bool _disposed = false;

  AskStatus get status => _status;

  /// The review: lines, sources with boundary and inclusion, size, the
  /// bot's data note ([AskPreview.dataUnknown]), [AskPreview.never].
  AskPreview? get preview => _preview;
  SearchProblemKind? get problem => _problem;

  /// What was sent, with the lines the send-time pass dropped.
  AskOutgoing? get sent => _sent;

  /// The confirmation step is required (non-empty excerpt).
  bool get needsDisclosure => !(_preview?.excerptEmpty ?? true);

  /// Bot contacts the user can ask, by name.
  Future<List<SearchPerson>> bots() async {
    final rows = await (_db.select(
      _db.contacts,
    )..where((c) => c.isBot.equals(true))).get();
    final list = [
      for (final c in rows)
        SearchPerson(
          id: c.deviceId,
          handle: c.userHandle,
          name: c.displayName,
          isBot: true,
        ),
    ]..sort((a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()));
    return list;
  }

  /// The default ask bot (identity id), or null.
  Future<String?> defaultBot() async => (await (_db.select(
    _db.backupState,
  )..where((b) => b.key.equals(askBotSettingKey))).getSingleOrNull())?.value;

  /// Sets (or with null clears) the default ask bot.
  Future<void> setDefaultBot(String? botId) async {
    if (botId == null) {
      await (_db.delete(
        _db.backupState,
      )..where((b) => b.key.equals(askBotSettingKey))).go();
    } else {
      await _db
          .into(_db.backupState)
          .insertOnConflictUpdate(
            BackupStateCompanion.insert(key: askBotSettingKey, value: botId),
          );
    }
    _notify();
  }

  /// Builds the review for [input] (`ask:` prefix optional). The bot is
  /// [botId] when given, else `ask:@ref`, else the default ask bot; with
  /// none the status is [AskStatus.needsBot]. Nothing is sent.
  Future<void> prepare(
    String input, {
    String? botId,
    SearchScope? scope,
  }) async {
    final prior = _preview;
    _input = input;
    _scope = scope;
    _sent = null;
    _problem = null;
    _preview = null;
    final text = input.trimLeft().toLowerCase().startsWith('ask:')
        ? input
        : 'ask: $input';
    final query = SearchQuery.parse(text, now: _now());
    final bots = await this.bots();
    SearchPerson? bot;
    if (botId != null) {
      bot = bots.where((b) => b.id == botId).firstOrNull;
    } else if (query.askBot != null) {
      bot = _resolve(bots, query.askBot!);
      if (bot == null) {
        return _fail(SearchProblemKind.unresolvedBot);
      }
    } else {
      final id = await defaultBot();
      bot = id == null ? null : bots.where((b) => b.id == id).firstOrNull;
    }
    if (bot == null) {
      _status = AskStatus.needsBot;
      _notify();
      return;
    }
    final roster = _roster;
    if (roster is ApiAskRoster) roster.refresh();
    _status = AskStatus.preparing;
    _notify();
    try {
      final directory = await _directory();
      BotRunDataNote? note;
      try {
        note = await _dataNoteOf?.call(bot.id);
      } on Object {
        // An old server or bot: the data note reads as unknown.
        note = null;
      }
      final preview =
          await AskBuilder(
            search: MessageSearch(
              source: DriftMessageSource(_db),
              directory: directory,
              hasLink: appHasLink,
            ),
            roster: _roster,
          ).preview(
            query: query,
            bot: BotRef(
              identityId: bot.id,
              name: bot.label,
              handle: bot.handle,
            ),
            data: note,
            scope: scope,
          );
      // A reconnect requires a fresh review. Keep explicit exclusions while
      // letting the new membership intervals decide default inclusions.
      var selection = preview;
      if (prior?.bot.identityId == bot.id) {
        for (final source in prior!.sources.where(
          (source) => !source.included,
        )) {
          selection = selection.withSource(source.key, included: false);
        }
        final off = {
          for (final source in prior.sources)
            if (!source.included) (source.conversationId, source.boundary),
        };
        for (final item in prior.items) {
          if (prior.removed.contains(item.messageId) ||
              off.contains((item.conversationId, item.boundary)) &&
                  selection.items.any(
                    (next) =>
                        next.messageId == item.messageId &&
                        next.boundary != item.boundary,
                  )) {
            selection = selection.withoutItem(item.messageId);
          }
        }
      }
      _preview = selection;
      _status = AskStatus.review;
      _notify();
    } on AskBuildException catch (e) {
      _fail(e.problem);
    }
  }

  /// Picks a bot for the prepared input (after [AskStatus.needsBot]).
  Future<void> pickBot(String botId, {bool makeDefault = false}) async {
    if (makeDefault) await setDefaultBot(botId);
    await prepare(_input ?? '', botId: botId, scope: _scope);
  }

  /// Switches the source [key] ([AskSource.key]) on or off.
  void setSourceIncluded(String key, bool included) {
    final p = _preview;
    if (p == null || _status != AskStatus.review) return;
    _preview = p.withSource(key, included: included);
    _notify();
  }

  /// Removes or restores one line.
  void setItemIncluded(String messageId, bool included) {
    final p = _preview;
    if (p == null || _status != AskStatus.review) return;
    _preview = included ? p.withItem(messageId) : p.withoutItem(messageId);
    _notify();
  }

  /// The disclosure confirmation: re-checks the confirmed selection against
  /// the database NOW and sends it. Returns what was sent, or null.
  Future<AskOutgoing?> confirm({bool Function()? stillConfirmed}) async {
    final p = _preview;
    if (p == null ||
        (_status != AskStatus.review && _status != AskStatus.failed)) {
      return null;
    }
    _status = AskStatus.sending;
    _notify();
    try {
      final roster = _roster;
      final denied = <String>{};
      if (roster is ApiAskRoster) {
        final before = await _directory();
        for (final id
            in p.selectedItems.map((item) => item.conversationId).toSet()) {
          final source = before.conversations[id];
          if (source != null &&
              source.isGroup &&
              !source.left &&
              !source.business &&
              !await roster.canReadNow(id)) {
            denied.add(id);
          }
        }
      }
      final current = await _directory();
      current.conversations.removeWhere((id, _) => denied.contains(id));
      final out = await AskBuilder.finalize(
        p,
        current: current,
        source: DriftMessageSource(_db),
      );
      if (stillConfirmed?.call() == false) {
        _status = AskStatus.review;
        _notify();
        return null;
      }
      await _ensureBotConversation(out.botId);
      if (stillConfirmed?.call() == false) {
        _status = AskStatus.review;
        _notify();
        return null;
      }
      await _send(out);
      _sent = out;
      _status = AskStatus.sent;
      _notify();
      return out;
    } on Object {
      _status = AskStatus.failed;
      _notify();
      return null;
    }
  }

  /// Cancels the review; nothing is sent.
  void cancel() {
    _preview = null;
    _status = AskStatus.idle;
    _notify();
  }

  static SearchPerson? _resolve(List<SearchPerson> bots, String ref) {
    final want = foldForSearch(ref.trim());
    final upper = ref.trim().toUpperCase();
    for (final b in bots) {
      if (b.handle?.toUpperCase() == upper) return b;
    }
    for (final b in bots) {
      final name = foldForSearch((b.name ?? '').trim());
      if (name == want || name.replaceAll(' ', '') == want) return b;
    }
    return null;
  }

  Future<SearchDirectory> _directory() => SearchDirectory.load(
    _db,
    selfIdentityId: selfIdentityId,
    selfNames: selfNames,
  );

  /// The bot's 1:1 conversation must exist for the send (a bot contact the
  /// user never wrote to has no row yet).
  Future<void> _ensureBotConversation(String botId) => _db
      .into(_db.conversations)
      .insert(
        ConversationsCompanion.insert(id: botId, type: 'direct'),
        mode: InsertMode.insertOrIgnore,
      );

  void _fail(SearchProblemKind problem) {
    _problem = problem;
    _status = AskStatus.invalid;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

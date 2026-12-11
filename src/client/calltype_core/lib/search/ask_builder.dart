// ---------------------------------------------------------------------------
// ask_builder.dart - the `ask:` excerpt, preview and send-time pass
// ---------------------------------------------------------------------------
// Contract: arch-canvas-search-ask.md sections 3.1 (flow), 3.2 (wire) and
// 3.4 (data for the UI). Decision D32.
//
// The rules that matter most, and why:
// - The budget is deterministic (newest first, 20 sources, 1000 characters
//   per line, 50 lines, 16 KiB of lines): the same data always gives the
//   same excerpt, so the preview the user confirms is what a rebuild gives.
// - Only `botIsMember` items start selected. Being a member is not consent
//   for history from before the bot joined, and a bot outside a
//   conversation or another person's 1:1 chat is a disclosure the user must
//   switch on source by source.
// - Business conversations, sensitive form rows, deleted messages and
//   conversations this identity left are NEVER part of an excerpt, whatever
//   the selection says: they are dropped before the budget and again at
//   send time ([AskBuilder.finalize]), which only ever removes lines.
// ---------------------------------------------------------------------------

import 'dart:convert';

import 'package:calltype_protocol/messaging/ask.dart';

import '../network/bot_dtos.dart' show BotRunDataNote;
import 'message_search.dart';
import 'search_query.dart';

/// Most characters of one excerpt message (section 3.1 step 2).
const maxAskLineChars = 1000;

/// Most UTF-8 bytes of the excerpt lines together.
const maxAskExcerptBytes = 16 * 1024;

/// How many search hits the builder walks at most before it stops looking.
const _maxCandidates = 2000;

/// The bot an `ask:` goes to.
class BotRef {
  const BotRef({required this.identityId, required this.name, this.handle});

  final String identityId;
  final String name;
  final String? handle;
}

/// Where a source conversation stands relative to the bot (section 3.1).
enum AskBoundary {
  /// The bot is in that group or channel and the messages are from after
  /// it joined (or it is the bot's own 1:1 chat). Selected by default.
  botIsMember,

  /// The bot is a member, but these messages are older than its membership.
  beforeBotJoined,

  /// The bot is not a member (or the roster gives no join time).
  botNotMember,

  /// A 1:1 chat with somebody else.
  otherPersonDirect,
}

/// What an excerpt never contains, whatever the user selects (the fixed
/// list the review shows).
enum AskExclusion {
  businessConversations,
  sensitiveFormData,
  deletedMessages,
  leftConversations,
  mediaBytes,
}

/// The bot's membership of one group conversation.
class AskMembership {
  const AskMembership({required this.member, this.joinedAt});

  static const none = AskMembership(member: false);

  final bool member;

  /// Null for a member = unknown, which counts as `botNotMember`.
  final DateTime? joinedAt;
}

/// Answers whether the bot is in a group conversation, and since when.
abstract interface class AskRoster {
  Future<AskMembership> botMembership(String conversationId, String botId);
}

/// One excerpt line.
class AskItem {
  const AskItem({
    required this.messageId,
    required this.conversationId,
    required this.conversationTitle,
    required this.senderId,
    required this.senderName,
    required this.time,
    required this.text,
    required this.line,
    required this.boundary,
    this.threadTitle,
    this.cut = false,
  });

  final String messageId;
  final String conversationId;
  final String conversationTitle;
  final String? threadTitle;
  final String senderId;
  final String senderName;
  final DateTime time;

  /// The message text as sent (newlines flattened, at most 1000 chars).
  final String text;

  /// The exact excerpt line.
  final String line;
  final AskBoundary boundary;

  /// [text] was cut to [maxAskLineChars].
  final bool cut;
}

/// One source: a conversation under one boundary. A conversation whose
/// messages straddle the bot's join time gives two sources.
class AskSource {
  const AskSource({
    required this.conversationId,
    required this.title,
    required this.count,
    required this.boundary,
    required this.included,
  });

  final String conversationId;
  final String title;
  final int count;
  final AskBoundary boundary;
  final bool included;

  String get key => '$conversationId/${boundary.name}';

  AskSource copyWith({bool? included}) => AskSource(
    conversationId: conversationId,
    title: title,
    count: count,
    boundary: boundary,
    included: included ?? this.included,
  );
}

/// The review of an `ask:` BEFORE anything is sent: the actual lines, the
/// sources with their boundary and inclusion, the bot's data note.
class AskPreview {
  const AskPreview({
    required this.bot,
    required this.data,
    required this.question,
    required this.query,
    required this.sources,
    required this.items,
    required this.truncated,
    this.removed = const {},
  });

  final BotRef bot;

  /// The bot's declaration (processing, retention); null = the bot states
  /// nothing ("unknown" in the review).
  final BotRunDataNote? data;
  final String question;

  /// The filter part as typed (`AskRequest.query`).
  final String query;
  final List<AskSource> sources;

  /// Every candidate line, oldest first (selected or not).
  final List<AskItem> items;

  /// The budget cut or skipped anything.
  final bool truncated;

  /// Message ids the user removed one by one.
  final Set<String> removed;

  /// The fixed list of what is never sent.
  static const never = AskExclusion.values;

  bool get dataUnknown => data == null;

  /// The lines that will be sent: items of included sources minus removed.
  List<AskItem> get selectedItems {
    final on = {
      for (final s in sources)
        if (s.included) s.key,
    };
    return [
      for (final i in items)
        if (on.contains('${i.conversationId}/${i.boundary.name}') &&
            !removed.contains(i.messageId))
          i,
    ];
  }

  /// UTF-8 bytes of the selected lines (joined by newlines).
  int get bytes => _linesBytes(selectedItems);

  /// The confirmation is required whenever this is false (section 3.1
  /// step 4: always when the excerpt is not empty).
  bool get excerptEmpty => selectedItems.isEmpty;

  /// Switches one source on or off.
  AskPreview withSource(String key, {required bool included}) => _copy(
    sources: [
      for (final s in sources)
        s.key == key ? s.copyWith(included: included) : s,
    ],
  );

  /// Removes a single line.
  AskPreview withoutItem(String messageId) =>
      _copy(removed: {...removed, messageId});

  /// Puts a removed line back.
  AskPreview withItem(String messageId) =>
      _copy(removed: {...removed}..remove(messageId));

  AskPreview _copy({List<AskSource>? sources, Set<String>? removed}) =>
      AskPreview(
        bot: bot,
        data: data,
        question: question,
        query: query,
        sources: sources ?? this.sources,
        items: items,
        truncated: truncated,
        removed: removed ?? this.removed,
      );
}

/// What the chat sends: the body, the additive `ask` object (null when it
/// would not fit 8 KiB) and the lines the send-time pass dropped.
class AskOutgoing {
  const AskOutgoing({
    required this.botId,
    required this.body,
    required this.ask,
    required this.sent,
    required this.dropped,
  });

  final String botId;
  final String body;
  final Map<String, dynamic>? ask;
  final List<AskItem> sent;
  final List<AskItem> dropped;
}

/// Why an `ask:` cannot be built.
class AskBuildException implements Exception {
  const AskBuildException(this.problem);
  final SearchProblemKind problem;

  @override
  String toString() => 'AskBuildException(${problem.name})';
}

int _linesBytes(List<AskItem> items) {
  if (items.isEmpty) return 0;
  var sum = items.length - 1;
  for (final i in items) {
    sum += utf8.encode(i.line).length;
  }
  return sum;
}

class AskBuilder {
  AskBuilder({required this.search, required this.roster});

  final MessageSearch search;
  final AskRoster roster;

  SearchDirectory get _dir => search.directory;

  /// Builds the preview of [query] (its `ask:` question and filters) for
  /// [bot]. Throws [AskBuildException] for an empty or too long question.
  Future<AskPreview> preview({
    required SearchQuery query,
    required BotRef bot,
    BotRunDataNote? data,
    SearchScope? scope,
  }) async {
    final question = query.question.trim();
    if (question.isEmpty ||
        question.length > maxAskQuestionLength ||
        question.contains(askSeparator)) {
      throw const AskBuildException(SearchProblemKind.badQuestion);
    }
    final candidates = await search.run(
      query,
      scope: scope,
      anyWord: true,
      limit: _maxCandidates,
    );
    final memberships = <String, AskMembership>{};
    final picked = <AskItem>[];
    final sourceOrder = <String>[];
    var bytes = 0;
    var truncated = candidates.truncated;
    for (final hit in candidates.hits) {
      final conv = _dir.conversations[hit.conversationId];
      // Never: business, left, unknown conversations (section 3.1).
      if (conv == null || conv.business || conv.left) continue;
      final flat = hit.text.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
      if (flat.isEmpty) continue;
      if (picked.length >= maxAskMessages) {
        truncated = true;
        break;
      }
      if (!sourceOrder.contains(conv.id)) {
        if (sourceOrder.length >= maxAskSources) {
          truncated = true;
          continue;
        }
      }
      final text = _cut(flat, maxAskLineChars);
      final line = askExcerptLine(
        conversationTitle: conv.title,
        threadTitle: hit.threadRootId == null
            ? null
            : _dir.threadTitle(conv.id, hit.threadRootId!),
        time: hit.createdAt,
        senderName: _dir.senderName(hit.senderId),
        text: text,
      );
      final added = utf8.encode(line).length + (picked.isEmpty ? 0 : 1);
      if (bytes + added > maxAskExcerptBytes) {
        truncated = true;
        break;
      }
      if (text.length < flat.length) truncated = true;
      if (!sourceOrder.contains(conv.id)) sourceOrder.add(conv.id);
      bytes += added;
      picked.add(
        AskItem(
          messageId: hit.messageId,
          conversationId: conv.id,
          conversationTitle: conv.title,
          threadTitle: hit.threadRootId == null
              ? null
              : _dir.threadTitle(conv.id, hit.threadRootId!),
          senderId: hit.senderId,
          senderName: _dir.senderName(hit.senderId),
          time: hit.createdAt,
          text: text,
          line: line,
          cut: text.length < flat.length,
          boundary: await _boundary(conv, bot, hit.createdAt, memberships),
        ),
      );
    }
    // Oldest first in the excerpt; ties by message id, so the result is the
    // same for the same data (List.sort is not stable).
    final items = [...picked]
      ..sort((a, b) {
        final t = a.time.compareTo(b.time);
        return t != 0 ? t : a.messageId.compareTo(b.messageId);
      });
    final sources = <String, AskSource>{};
    for (final i in items) {
      final key = '${i.conversationId}/${i.boundary.name}';
      final s = sources[key];
      sources[key] = AskSource(
        conversationId: i.conversationId,
        title: i.conversationTitle,
        count: (s?.count ?? 0) + 1,
        boundary: i.boundary,
        included: i.boundary == AskBoundary.botIsMember,
      );
    }
    return AskPreview(
      bot: bot,
      data: data,
      question: question,
      query: _cut(query.filterText, maxAskQueryLength),
      sources: sources.values.toList(),
      items: items,
      truncated: truncated,
    );
  }

  Future<AskBoundary> _boundary(
    SearchConversation conv,
    BotRef bot,
    DateTime at,
    Map<String, AskMembership> cache,
  ) async {
    if (!conv.isGroup) {
      return conv.id == bot.identityId
          ? AskBoundary.botIsMember
          : AskBoundary.otherPersonDirect;
    }
    final m = cache[conv.id] ??= await _membership(conv.id, bot.identityId);
    final joined = m.joinedAt;
    if (!m.member || joined == null) return AskBoundary.botNotMember;
    return at.isBefore(joined)
        ? AskBoundary.beforeBotJoined
        : AskBoundary.botIsMember;
  }

  Future<AskMembership> _membership(String conv, String bot) async {
    try {
      return await roster.botMembership(conv, bot);
    } on Object {
      // Unknown membership must never widen the default selection.
      return AskMembership.none;
    }
  }

  /// The send-time pass (section 3.1 step 5): runs on the CONFIRMED
  /// selection only and re-applies every exclusion against [current] (the
  /// directory as it is now) and [source] (the rows as they are now). What
  /// it returns is exactly the confirmed lines minus such drops.
  static Future<AskOutgoing> finalize(
    AskPreview confirmed, {
    required SearchDirectory current,
    required MessageSource source,
  }) async {
    final selected = confirmed.selectedItems;
    final rows = {
      for (final r in await source.byIds(selected.map((i) => i.messageId)))
        r.id: r,
    };
    final sent = <AskItem>[];
    final dropped = <AskItem>[];
    for (final item in selected) {
      final row = rows[item.messageId];
      final conv = current.conversations[item.conversationId];
      final ok =
          row != null &&
          !row.deleted &&
          row.conversationId == item.conversationId &&
          conv != null &&
          !conv.business &&
          !conv.left;
      (ok ? sent : dropped).add(item);
    }
    Map<String, dynamic>? askOf(List<AskItem> items) {
      final counts = <String, int>{};
      final titles = <String, String>{};
      for (final i in items) {
        counts[i.conversationId] = (counts[i.conversationId] ?? 0) + 1;
        titles[i.conversationId] = i.conversationTitle;
      }
      return AskRequest(
        question: confirmed.question,
        query: confirmed.query,
        count: items.length,
        truncated: confirmed.truncated,
        sources: [
          for (final e in counts.entries)
            AskSourceRef(
              conversationId: e.key,
              title: askSourceTitle(titles[e.key]!),
              count: e.value,
            ),
        ],
      ).fitToJson();
    }

    var ask = askOf(sent);
    if (ask == null && sent.isNotEmpty) {
      // WHY drop the excerpt: the `ask` key is the read-only marker for the
      // bot. When not even the bare question fits it (only possible with a
      // question full of escaped control characters), an excerpt sent
      // without it would reach the bot as ordinary chat with tools enabled.
      dropped.addAll(sent);
      sent.clear();
      ask = askOf(sent);
    }
    final body = composeAskBody(confirmed.question, [
      for (final i in sent) i.line,
    ]);
    return AskOutgoing(
      botId: confirmed.bot.identityId,
      body: body,
      ask: ask,
      sent: sent,
      dropped: dropped,
    );
  }
}

/// The excerpt line of section 3.2:
/// `[<conversation title>[ > <thread title>] <YYYY-MM-DD HH:mm>] <sender>: <text>`
/// in the asker's LOCAL time, newlines as spaces.
String askExcerptLine({
  required String conversationTitle,
  String? threadTitle,
  required DateTime time,
  required String senderName,
  required String text,
}) {
  String flat(String s) => s.replaceAll(RegExp(r'[\r\n]+'), ' ');
  final t = time.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp =
      '${t.year.toString().padLeft(4, '0')}-${two(t.month)}-${two(t.day)} '
      '${two(t.hour)}:${two(t.minute)}';
  final where = threadTitle == null || threadTitle.isEmpty
      ? flat(conversationTitle)
      : '${flat(conversationTitle)} > ${flat(threadTitle)}';
  return '[$where $stamp] ${flat(senderName)}: ${flat(text)}';
}

/// [text] cut to [max] UTF-16 code units without splitting a surrogate pair.
String _cut(String text, int max) {
  if (text.length <= max) return text;
  var end = max;
  final last = text.codeUnitAt(end - 1);
  if (last >= 0xd800 && last <= 0xdbff) end--;
  return text.substring(0, end);
}

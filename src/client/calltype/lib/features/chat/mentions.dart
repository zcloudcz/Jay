import 'package:calltype_core/messaging/mentions.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import '../../shared/models/member_names.dart';

/// Logic for @mention suggestions in groups and space channels. No widgets;
/// the shared MemberNames precedence is directly unit-testable.

/// One row in the suggestion list.
class MentionCandidate {
  const MentionCandidate({
    required this.label,
    required this.token,
    this.detail,
    this.isBot = false,
    this.id,
    this.profileName,
  });

  /// The member's identity id, sent in the structured `mentions` list when
  /// the candidate is picked (contract section 8). Null = text only.
  final String? id;

  /// What the user sees (their own local name for the contact, if any).
  final String label;

  /// Secondary line, the member's handle.
  final String? detail;

  /// The member's own profile name, when it differs from [label] (the user
  /// renamed the contact): searchable, and worth showing next to the handle.
  final String? profileName;

  /// What is inserted after the `@`.
  final String token;
  final bool isBot;
}

/// The `@partial` word the cursor currently sits in.
class MentionQuery {
  const MentionQuery(this.start, this.query);

  /// Index of the `@` in the text.
  final int start;

  /// Text typed after the `@` (may be empty).
  final String query;
}

bool _isSpace(String ch) => ch.trim().isEmpty;

/// Returns the mention being typed at [cursor], or null.
///
/// The `@` must open the text or follow whitespace, so e-mail addresses
/// (`a@b.cz`) never trigger suggestions, and there must be no whitespace
/// between the `@` and the cursor.
MentionQuery? activeMentionQuery(String text, int cursor) {
  if (cursor < 0 || cursor > text.length) return null;
  for (var i = cursor - 1; i >= 0; i--) {
    final ch = text[i];
    if (_isSpace(ch)) return null;
    if (ch == '@') {
      if (i > 0 && !_isSpace(text[i - 1])) return null;
      return MentionQuery(i, text.substring(i + 1, cursor));
    }
  }
  return null;
}

/// Replaces the partial `@query` (from `q.start` to [cursor]) with
/// `@token ` and returns the new text plus the cursor after the space.
({String text, int cursor}) applyMention(
  String text,
  MentionQuery q,
  int cursor,
  String token,
) {
  final inserted = '@$token ';
  return (
    text: text.replaceRange(q.start, cursor, inserted),
    cursor: q.start + inserted.length,
  );
}

/// A suggestion the user picked: the inserted token and whom it means.
typedef PickedMention = ({String token, String id});

final _tokenTail = RegExp(r'[\p{L}\p{N}_-]', unicode: true);

/// Where the [tokens] stand in [text] as `@token`, in text order. At every
/// `@` the LONGEST token wins, so `@Echo Smith` is never also `@Echo`.
///
/// WHY a boundary on both sides: the same rule as [activeMentionQuery] (an
/// `@` opens the text or follows whitespace), and `@Hermes` must not count
/// inside `@HermesBackup`, which may be another member.
List<({int start, int end, String token})> _tokenSpans(
  String text,
  Iterable<String> tokens,
) {
  final ordered = {
    for (final t in tokens)
      if (t.isNotEmpty) t,
  }.toList()..sort((a, b) => b.length.compareTo(a.length));
  final spans = <({int start, int end, String token})>[];
  if (ordered.isEmpty) return spans;
  var i = 0;
  while (i < text.length) {
    if (text[i] != '@' || (i > 0 && !_isSpace(text[i - 1]))) {
      i++;
      continue;
    }
    String? found;
    for (final token in ordered) {
      final end = i + 1 + token.length;
      if (!text.startsWith(token, i + 1)) continue;
      if (end < text.length && _tokenTail.hasMatch(_charAt(text, end))) {
        continue;
      }
      found = token;
      break;
    }
    if (found == null) {
      i++;
      continue;
    }
    spans.add((start: i, end: i + 1 + found.length, token: found));
    i += 1 + found.length;
  }
  return spans;
}

/// One code point of [text] at [index] (a surrogate pair stays whole).
String _charAt(String text, int index) {
  final unit = text.codeUnitAt(index);
  if (unit >= 0xD800 && unit <= 0xDBFF && index + 1 < text.length) {
    return text.substring(index, index + 2);
  }
  return text[index];
}

/// The picks of [picked] (in pick order, oldest first) that [text] still
/// holds; the user may have deleted or retyped a mention after picking it.
///
/// WHY not one independent search per pick: the composer keeps what was
/// picked, not where. Pick the bot "Echo", delete it, then pick the person
/// "Echo Smith": a per-pick search finds `@Echo` inside `@Echo Smith` and
/// would address the bot nobody sees in the text. So every `@` belongs to
/// the longest picked token there, and a token that was picked for several
/// identities counts only for the LATEST ones, as many as it has places in
/// the text (pick the bot "Echo", delete it, pick a person also shown as
/// "Echo": one `@Echo` is left and it is the person).
List<PickedMention> survivingPicks(
  String text,
  Iterable<PickedMention> picked,
) {
  final picks = picked.toList();
  final places = <String, int>{};
  for (final s in _tokenSpans(text, [for (final p in picks) p.token])) {
    places[s.token] = (places[s.token] ?? 0) + 1;
  }
  final keep = <PickedMention>{};
  final taken = <String, Set<String>>{};
  for (final p in picks.reversed) {
    final ids = taken.putIfAbsent(p.token, () => {});
    if (ids.contains(p.id) || ids.length >= (places[p.token] ?? 0)) continue;
    ids.add(p.id);
    keep.add(p);
  }
  final seen = <PickedMention>{};
  return [
    for (final p in picks.reversed)
      if (keep.contains(p) && seen.add(p)) p,
  ].reversed.toList();
}

/// Identity ids of the [picked] mentions still in [text] (see
/// [survivingPicks]), deduplicated, in pick order.
List<String> mentionedIds(String text, Iterable<PickedMention> picked) {
  final result = <String>[];
  for (final p in survivingPicks(text, picked)) {
    if (!result.contains(p.id)) result.add(p.id);
  }
  return result;
}

/// The ids a composer text mentions (mentions spec section 1): the picked
/// suggestions still in [text], then every bot of [bots] whose public name
/// or handle is typed after an `@`.
///
/// WHY the picked spans are taken out before the bots are looked for: a
/// picked token is the user's OWN name for a member and says who is meant.
/// A person the user calls "Echo" must not also address a bot whose
/// profile name is "Echo" (it would start a turn of that bot and make the
/// token ambiguous for every receiver). Typed text that no pick covers
/// still finds a bot by name, so a restored or hand-typed `@Echo` works.
List<String> composerMentionIds(
  String text, {
  required Iterable<PickedMention> picked,
  Iterable<({String id, String? name, String? handle})> bots = const [],
  Iterable<MentionCandidate> members = const [],
}) {
  final picks = picked.toList();
  final ids = mentionedIds(text, picks);
  // The same spans [survivingPicks] counted, blanked so the words around
  // them do not join up.
  final rest = StringBuffer();
  var from = 0;
  for (final s in _tokenSpans(text, [for (final p in picks) p.token])) {
    rest
      ..write(text.substring(from, s.start))
      ..write(' ');
    from = s.end;
  }
  rest.write(text.substring(from));
  // Typed names are not picks: every bot that goes by the typed name is
  // addressed, there is no "latest" among them.
  final byToken = <String, List<String>>{};
  for (final bot in bots) {
    for (final name in [bot.name, bot.handle]) {
      if (name == null || name.isEmpty) continue;
      byToken.putIfAbsent(name.toLowerCase(), () => []).add(bot.id);
    }
  }
  // Human members and bots use the same local nickname/profile/handle
  // resolver in both standalone groups and space channels. Picked spans
  // above still win when two members share a visible name.
  for (final member in members) {
    if (member.id == null) continue;
    for (final name in [
      member.label,
      member.token,
      member.profileName,
      member.detail,
    ]) {
      if (name == null || name.trim().isEmpty) continue;
      byToken.putIfAbsent(name.toLowerCase(), () => []).add(member.id!);
    }
  }
  final typed = <String>[
    for (final s in _tokenSpans(rest.toString().toLowerCase(), byToken.keys))
      ...byToken[s.token]!,
  ];
  return {...ids, ...typed}.toList();
}

/// Case-insensitive "contains" on label (the user's own name for the
/// member), profile name, token and detail (handle); empty = all.
List<MentionCandidate> filterMentions(
  List<MentionCandidate> all,
  String query,
) {
  final needle = query.toLowerCase();
  if (needle.isEmpty) return all;
  return all
      .where(
        (c) =>
            c.label.toLowerCase().contains(needle) ||
            c.token.toLowerCase().contains(needle) ||
            (c.profileName?.toLowerCase().contains(needle) ?? false) ||
            (c.detail?.toLowerCase().contains(needle) ?? false),
      )
      .toList();
}

Contact? _contactFor(List<Contact> contacts, String deviceId) {
  for (final c in contacts) {
    if (c.deviceId.toLowerCase() == deviceId.toLowerCase()) return c;
  }
  return null;
}

/// Builds the suggestion list for a group from the server's member list and
/// the local contacts.
List<MentionCandidate> buildMentionCandidates({
  required List<GroupMemberInfo> members,
  required List<Contact> contacts,
  required String myIdentityId,
  MemberNames? names,
}) {
  final resolver = names ?? MemberNames.fromContacts(contacts);
  final result = <MentionCandidate>[];
  for (final member in members) {
    if (member.deviceId.toLowerCase() == myIdentityId.toLowerCase()) continue;
    final contact = _contactFor(contacts, member.deviceId);
    final handle = member.userHandle ?? contact?.userHandle;
    // Old server and not a contact: nothing a bot (or a person) could match.
    if (handle == null) continue;
    final serverName = _nonEmpty(member.displayName);
    final label = resolver.title(
      identityId: member.deviceId,
      profileName: serverName,
      handle: handle,
    );
    result.add(
      MentionCandidate(
        // The token is what the user calls the member (mentions spec
        // section 1): the text reads the way the user thinks. WHY that is
        // safe now: the message names the member by ID (`mentions`) and
        // says which text stands for it (`mentionTokens`), so bots and
        // every viewer resolve it without knowing this local name.
        token: label,
        label: label,
        detail: handle,
        profileName: serverName != null && serverName != label
            ? serverName
            : null,
        isBot: member.isBot || (contact?.isBot ?? false),
        id: member.deviceId.toLowerCase(),
      ),
    );
  }
  return result;
}

String? _nonEmpty(String? value) {
  final trimmed = value?.trim() ?? '';
  return trimmed.isEmpty ? null : trimmed;
}

/// The names [id] may appear under after an `@` in a text THIS user wrote
/// or reads: the user's own name for the contact, the profile name, the
/// handle.
List<String> mentionNamesOf(
  String id, {
  required List<GroupMemberInfo> members,
  required List<Contact> contacts,
}) {
  final key = id.toLowerCase();
  final names = <String>[];
  for (final c in contacts) {
    if (c.deviceId.toLowerCase() != key) continue;
    names.addAll([?_nonEmpty(c.displayName), c.userHandle]);
  }
  for (final m in members) {
    if (m.deviceId.toLowerCase() != key) continue;
    names.addAll([?_nonEmpty(m.displayName), ?m.userHandle]);
  }
  return names;
}

/// `mentionTokens` for a message this user sends: for every id of
/// [mentions], the text written after `@` for it in [text]. An id whose
/// name is not in the text (or is ambiguous) gets no token; it is still
/// mentioned by id.
///
/// [known]: the tokens the message already carries (an edit). WHY they
/// count next to the current names: the user may have renamed the contact
/// since sending, and the unchanged `@OldName` in the edited text must
/// keep naming the same member.
List<MentionToken> outgoingMentionTokens(
  String text,
  List<String> mentions, {
  required List<GroupMemberInfo> members,
  required List<Contact> contacts,
  List<MentionToken> known = const [],
}) {
  final ids = [for (final id in mentions) id.toLowerCase()];
  // Every name as a token: with [tokens] an id is looked for by its
  // tokens only, and here both sources must count for each id.
  List<MentionToken> namesFor(Iterable<String> wanted) => [
    for (final t in known)
      if (wanted.contains(t.id)) t,
    for (final id in wanted)
      for (final name in mentionNamesOf(
        id,
        members: members,
        contacts: contacts,
      ))
        MentionToken(id: id, token: name),
  ];
  var spans = locateMentions(text, mentions: ids, tokens: namesFor(ids));
  // WHY a second pass for the ids the first one did not find: a name two
  // mentioned identities go by marks nobody (the user calls a person
  // "Echo" and also addresses the bot "Echo" by its handle). Every id of
  // [mentions] is there because the composer found it in this text, so an
  // id that is already placed by another name (the bot's handle) does not
  // contest the shared one: it belongs to the id that has no place yet.
  // Two ids that both have no other place stay ambiguous (no token; both
  // are still mentioned by id).
  final placed = {for (final s in spans) s.id};
  final missing = [
    for (final id in ids)
      if (!placed.contains(id)) id,
  ];
  if (missing.isNotEmpty && placed.isNotEmpty) {
    final extra = locateMentions(
      text,
      mentions: missing,
      tokens: namesFor(missing),
    ).where((e) => !spans.any((s) => e.start < s.end && s.start < e.end));
    spans = [...spans, ...extra]..sort((a, b) => a.start.compareTo(b.start));
  }
  final tokens = <MentionToken>[];
  final seen = <String>{};
  for (final s in spans) {
    final token = text.substring(s.start + 1, s.end);
    if (!isValidMentionToken(token)) continue;
    if (seen.add('${s.id}\n${token.toLowerCase()}')) {
      tokens.add(MentionToken(id: s.id, token: token));
    }
  }
  return tokens;
}

/// One mention to draw inside a message bubble: `text.substring(start,
/// end)` (the `@token` the sender wrote) is shown as a chip saying
/// `@[label]`.
class MentionView {
  const MentionView({
    required this.start,
    required this.end,
    required this.id,
    required this.label,
    this.isSelf = false,
    this.isBot = false,
  });

  final int start;
  final int end;

  /// The mentioned identity (lower-case): a tap opens that member.
  final String id;

  /// THIS viewer's name for the identity, without the `@`: the own contact
  /// name, else the profile name, else the handle, else the text as sent.
  final String label;

  /// The viewer itself is mentioned (draw it stronger).
  final bool isSelf;
  final bool isBot;
}

/// The chips of a message (mentions spec section 3), in text order.
///
/// [ids] and [tokens] are the stored structured mentions of the message
/// (see `mention_store.dart`); no ids = no chips, the text stays as sent.
/// An id without a token (a sender before 1.4.0, a bot) is found by the
/// member's profile name or handle, which is what those senders write.
List<MentionView> mentionViews(
  String text, {
  MemberNames? names,
  required List<String> ids,
  List<MentionToken> tokens = const [],
  required List<GroupMemberInfo> members,
  required List<Contact> contacts,
  required String myIdentityId,
}) {
  if (ids.isEmpty) return const [];
  final me = myIdentityId.toLowerCase();
  GroupMemberInfo? memberOf(String id) {
    for (final m in members) {
      if (m.deviceId.toLowerCase() == id) return m;
    }
    return null;
  }

  Contact? contactOf(String id) {
    for (final c in contacts) {
      if (c.deviceId.toLowerCase() == id) return c;
    }
    return null;
  }

  final spans = locateMentions(
    text,
    mentions: ids,
    tokens: tokens,
    // Public names only: the SENDER never knew this viewer's contact names.
    namesOf: (id) {
      final m = memberOf(id);
      return [?_nonEmpty(m?.displayName), ?m?.userHandle];
    },
  );
  return [
    for (final s in spans)
      // WHY only a member of this chat or an own contact becomes a chip:
      // ids and tokens are the SENDER's claim. `@TrustedAdmin` bound to an
      // id this device knows nothing about would otherwise be drawn as a
      // highlighted, tappable identity under the sender's label. Unknown
      // ids stay plain text, exactly as sent.
      if (memberOf(s.id) != null || contactOf(s.id) != null)
        MentionView(
          start: s.start,
          end: s.end,
          id: s.id,
          label:
              (names == null
                  ? _nonEmpty(contactOf(s.id)?.displayName)
                  : names.nickname(s.id)) ??
              _nonEmpty(memberOf(s.id)?.displayName) ??
              memberOf(s.id)?.userHandle ??
              contactOf(s.id)?.userHandle ??
              text.substring(s.start + 1, s.end),
          isSelf: s.id == me,
          isBot:
              (memberOf(s.id)?.isBot ?? false) ||
              (contactOf(s.id)?.isBot ?? false),
        ),
  ];
}

/// Whether [senderId] is a bot, by the group's member profiles or the local
/// contact flag. Decides whether a message's buttons are drawn: buttons from
/// a human are never shown (agent messaging design, security: phishing).
bool isBotSender(
  String senderId, {
  required List<GroupMemberInfo> members,
  required List<Contact> contacts,
}) {
  final id = senderId.toLowerCase();
  for (final m in members) {
    if (m.deviceId.toLowerCase() == id && m.isBot) return true;
  }
  for (final c in contacts) {
    if (c.deviceId.toLowerCase() == id && c.isBot) return true;
  }
  return false;
}

/// Name shown above another member's message in a group: the user's own name
/// for the contact, else the member's profile name, else a handle, else the
/// raw id.
String senderLabel(
  String senderId, {
  required List<GroupMemberInfo> members,
  required List<Contact> contacts,
}) {
  final contact = _contactFor(contacts, senderId);
  GroupMemberInfo? member;
  for (final m in members) {
    if (m.deviceId == senderId) member = m;
  }
  return contact?.displayName ??
      member?.displayName ??
      member?.userHandle ??
      contact?.userHandle ??
      senderId;
}

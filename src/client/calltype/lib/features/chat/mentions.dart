import 'package:calltype_core/messaging/mentions.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';

/// Pure logic for @mention suggestions in group chats (no Flutter imports so
/// it is trivially unit-testable).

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

/// Identity ids of [picked] mentions whose `@token` is still in [text]
/// (the user may have deleted or retyped it after picking), deduplicated.
///
/// WHY a boundary on both sides: the same rule as [activeMentionQuery] (an
/// `@` opens the text or follows whitespace), and `@Hermes` must not count
/// inside `@HermesBackup`, which may be another member.
List<String> mentionedIds(String text, Iterable<PickedMention> picked) {
  final result = <String>[];
  for (final p in picked) {
    if (result.contains(p.id)) continue;
    final pattern = RegExp(
      '(?:^|\\s)@${RegExp.escape(p.token)}(?![\\p{L}\\p{N}_-])',
      unicode: true,
    );
    if (pattern.hasMatch(text)) result.add(p.id);
  }
  return result;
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
    if (c.deviceId == deviceId) return c;
  }
  return null;
}

/// Builds the suggestion list for a group from the server's member list and
/// the local contacts.
List<MentionCandidate> buildMentionCandidates({
  required List<GroupMemberInfo> members,
  required List<Contact> contacts,
  required String myIdentityId,
}) {
  final result = <MentionCandidate>[];
  for (final member in members) {
    if (member.deviceId == myIdentityId) continue;
    final contact = _contactFor(contacts, member.deviceId);
    final handle = member.userHandle ?? contact?.userHandle;
    // Old server and not a contact: nothing a bot (or a person) could match.
    if (handle == null) continue;
    final serverName = _nonEmpty(member.displayName);
    final label = _nonEmpty(contact?.displayName) ?? serverName ?? handle;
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
        id: member.deviceId,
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
List<MentionToken> outgoingMentionTokens(
  String text,
  List<String> mentions, {
  required List<GroupMemberInfo> members,
  required List<Contact> contacts,
}) {
  final spans = locateMentions(
    text,
    mentions: mentions,
    namesOf: (id) => mentionNamesOf(id, members: members, contacts: contacts),
  );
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
      MentionView(
        start: s.start,
        end: s.end,
        id: s.id,
        label:
            _nonEmpty(contactOf(s.id)?.displayName) ??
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

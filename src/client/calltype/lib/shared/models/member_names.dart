// ---------------------------------------------------------------------------
// member_names.dart - the name a viewer sees for a person or a bot
// ---------------------------------------------------------------------------
// One rule for every member list (spec 2026-12-17-any-device-management C3,
// the rule chats and mentions follow since 1.4.0):
//   1. the viewer's own name for the contact (the nickname set on this
//      identity, synced between its devices),
//   2. else the profile name the member published (bots: their display
//      name),
//   3. else the handle (CT-XXXX-XXXX).
// WHY a class instead of `a ?? b ?? c` at each call site: the space member
// list showed bots as bare handles because it skipped step 1 and treated an
// empty profile name as a name. Lists that resolve names differently make
// one person look like two.
// ---------------------------------------------------------------------------

import 'package:calltype_core/storage/database.dart';

class MemberNames {
  MemberNames(Map<String, String> nicknames)
    : _nicknames = {
        for (final e in nicknames.entries)
          if (e.value.trim().isNotEmpty) e.key.toLowerCase(): e.value.trim(),
      };

  /// No contacts known (tests, a device before its first sync).
  static final empty = MemberNames(const {});

  /// The viewer's names from the local contacts (keyed by identity id).
  static Future<MemberNames> load(AppDatabase db) async {
    final contacts = await db.select(db.contacts).get();
    return MemberNames.fromContacts(contacts);
  }

  factory MemberNames.fromContacts(Iterable<Contact> contacts) {
    return MemberNames({
      for (final c in contacts)
        if (c.displayName != null) c.deviceId: c.displayName!,
    });
  }

  final Map<String, String> _nicknames;

  /// The viewer's own name for [identityId], or null.
  String? nickname(String identityId) => _nicknames[identityId.toLowerCase()];

  /// Steps 1 and 2: null means "show the handle".
  String? name(String identityId, String? profileName) {
    final profile = profileName?.trim() ?? '';
    return nickname(identityId) ?? (profile.isEmpty ? null : profile);
  }

  /// All three steps. [handle] may be empty (an old server row): the id is
  /// then the last resort, so a row is never blank.
  String title({
    required String identityId,
    String? profileName,
    String? handle,
  }) {
    final h = handle?.trim() ?? '';
    return name(identityId, profileName) ?? (h.isEmpty ? identityId : h);
  }

  /// The profile name when it differs from what is shown (a subtitle that
  /// tells the viewer how the member calls itself), else null.
  String? profileIfDifferent(String identityId, String? profileName) {
    final profile = profileName?.trim() ?? '';
    final nick = nickname(identityId);
    return nick != null && profile.isNotEmpty && profile != nick
        ? profile
        : null;
  }
}

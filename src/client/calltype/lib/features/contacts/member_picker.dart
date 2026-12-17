import 'package:calltype_core/storage/database.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../l10n/l10n.dart';
import '../../shared/models/member_names.dart';
import '../../shared/widgets/bot_badge.dart';
import 'contacts_controller.dart';

/// Both groups and spaces add identities from the local contact list.
Future<Contact?> pickNewMember(
  BuildContext context,
  Iterable<String> existing,
) async {
  final ids = existing.map((id) => id.toLowerCase()).toSet();
  final contacts = context.read<ContactsController?>();
  if (contacts != null && contacts.contacts.isEmpty) {
    await contacts.loadContacts();
  }
  if (!context.mounted) return null;
  final l = context.l10n;
  return showDialog<Contact>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(l.spaceAddMember),
      content: contacts == null
          ? Text(l.spaceNoContacts)
          : SizedBox(
              width: 360,
              child: ListenableBuilder(
                listenable: contacts,
                builder: (context, _) => _memberList(context, contacts, ids),
              ),
            ),
    ),
  );
}

Widget _memberList(
  BuildContext context,
  ContactsController contacts,
  Set<String> ids,
) {
  final available = [
    for (final contact in contacts.contacts)
      if (!ids.contains(contact.deviceId.toLowerCase())) contact,
  ];
  if (available.isEmpty) return Text(context.l10n.spaceNoContacts);
  // The controller already loaded these rows from the contacts table.
  final names = MemberNames({
    for (final c in available) c.deviceId: c.displayName ?? '',
  });
  // Only request profiles as rows come into view. The controller
  // notifies us when a cached or remote profile becomes available.
  return ListView.builder(
    shrinkWrap: true,
    itemCount: available.length,
    itemBuilder: (context, index) {
      final contact = available[index];
      final id = contact.deviceId;
      final profile = names.nickname(id) == null
          ? contacts.peerProfile(id)
          : null;
      return ListTile(
        key: ValueKey(id),
        onTap: () => Navigator.pop(context, contact),
        title: NameWithBotBadge(
          name: names.title(
            identityId: id,
            profileName: profile?.displayName,
            handle: contact.userHandle,
          ),
          isBot: contact.isBot,
        ),
      );
    },
  );
}

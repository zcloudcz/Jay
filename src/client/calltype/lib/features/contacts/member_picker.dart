import 'package:calltype_core/storage/database.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../l10n/l10n.dart';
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
  final available = [
    for (final contact in contacts?.contacts ?? const <Contact>[])
      if (!ids.contains(contact.deviceId.toLowerCase())) contact,
  ];
  final l = context.l10n;
  return showDialog<Contact>(
    context: context,
    builder: (context) => SimpleDialog(
      title: Text(l.spaceAddMember),
      children: [
        if (available.isEmpty)
          SimpleDialogOption(child: Text(l.spaceNoContacts)),
        for (final contact in available)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, contact),
            child: NameWithBotBadge(
              name: contact.displayName?.trim().isNotEmpty == true
                  ? contact.displayName!.trim()
                  : contact.userHandle,
              isBot: contact.isBot,
            ),
          ),
      ],
    ),
  );
}

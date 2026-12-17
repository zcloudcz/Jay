import 'dart:typed_data';

import 'package:calltype/features/contacts/contacts_controller.dart';
import 'package:calltype/features/contacts/member_picker.dart';
import 'package:calltype/features/groups/group_create_screen.dart';
import 'package:calltype/shared/widgets/bot_badge.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../helpers/localized_app.dart';

class _Contacts extends ContactsController {
  _Contacts(AppDatabase db) : super(database: db);

  PeerProfile? profile;
  final requests = <String>{};

  @override
  PeerProfile? peerProfile(String deviceId) {
    requests.add(deviceId);
    return profile;
  }

  void publishName() {
    profile = PeerProfile(
      handle: 'CT-HERM-1234',
      displayName: 'Hermes',
      isBot: true,
      fetchedAt: DateTime.now(),
    );
    notifyListeners();
  }
}

Contact _bot(String nickname) => Contact(
  deviceId: 'bot',
  userHandle: 'CT-HERM-1234',
  displayName: nickname,
  identityKey: Uint8List(32),
  verified: false,
  addedAt: DateTime.utc(2026),
  isBot: true,
  nameChangedAt: 0,
);

void main() {
  for (final nickname in ['   ', ' My helper ']) {
    final hasNickname = nickname.trim().isNotEmpty;
    testWidgets(
      hasNickname
          ? 'new group prefers a nickname over the bot profile'
          : 'new group keeps the selection when a bot profile arrives',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final contacts = _Contacts(db);
        addTearDown(contacts.dispose);
        final bot = _bot(nickname);
        await tester.runAsync(() => db.into(db.contacts).insert(bot));
        if (hasNickname) contacts.publishName();
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              Provider.value(value: db),
              Provider.value(value: ApiClient(baseUrl: 'http://unused')),
              ChangeNotifierProvider<ContactsController>.value(value: contacts),
            ],
            child: localizedApp(home: const GroupCreateScreen()),
          ),
        );
        // Queue a read behind the screen's initial contacts query.
        await tester.runAsync(() => db.select(db.contacts).get());
        await tester.pumpAndSettle();
        final row = find.byType(CheckboxListTile);
        expect(find.byType(BotBadge), findsOneWidget);
        if (hasNickname) {
          expect(contacts.requests, isEmpty);
          expect(find.text('My helper'), findsOneWidget);
          expect(find.text('Hermes'), findsNothing);
        } else {
          expect(contacts.requests, {'bot'});
          expect(find.text(bot.userHandle), findsOneWidget);
          await tester.tap(row);
          await tester.pump();
          contacts.publishName();
          await tester.pumpAndSettle();
          expect(find.text('Hermes'), findsOneWidget);
          expect(find.text(bot.userHandle), findsOneWidget);
          expect(tester.widget<CheckboxListTile>(row).value, isTrue);
        }
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(db.close);
      },
    );

    testWidgets(
      hasNickname
          ? 'picker prefers the local nickname to a published bot name'
          : 'picker updates the handle when a bot publishes a name',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final contacts = _Contacts(db);
        addTearDown(contacts.dispose);
        final bot = _bot(nickname);
        await tester.runAsync(() async {
          await db.into(db.contacts).insert(bot);
          await db
              .into(db.contacts)
              .insert(
                bot.copyWith(deviceId: 'existing', userHandle: 'CT-EXIS-1234'),
              );
          await contacts.loadContacts();
        });
        if (hasNickname) contacts.publishName();
        Contact? selected;
        await tester.pumpWidget(
          localizedApp(
            home: ChangeNotifierProvider<ContactsController>.value(
              value: contacts,
              child: Builder(
                builder: (context) => IconButton(
                  icon: const Icon(Icons.person_add),
                  onPressed: () async {
                    selected = await pickNewMember(context, ['EXISTING']);
                  },
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byIcon(Icons.person_add));
        await tester.pumpAndSettle();
        expect(find.byType(BotBadge), findsOneWidget);
        if (hasNickname) {
          expect(contacts.requests, isEmpty);
        } else {
          expect(find.text(bot.userHandle), findsOneWidget);
          expect(contacts.requests, {'bot'});
          contacts.publishName();
          await tester.pump();
        }
        expect(find.text(bot.userHandle), findsNothing);
        expect(
          find.text('Hermes'),
          hasNickname ? findsNothing : findsOneWidget,
        );
        await tester.tap(find.text(hasNickname ? 'My helper' : 'Hermes'));
        await tester.pumpAndSettle();
        expect(selected?.deviceId, bot.deviceId);
        await tester.runAsync(db.close);
      },
    );
  }
}

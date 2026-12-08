
import 'package:calltype/core/network/signalr_client.dart';
import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/chat_screen.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/chat_list/chat_list_controller.dart';
import 'package:calltype/features/contacts/contacts_controller.dart';
import 'package:calltype/features/forms/form_summary.dart';
import 'package:calltype/features/forms/form_widgets.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../helpers/localized_app.dart';
import '../../helpers/test_device.dart';

/// The form card inside the chat screen (spec 2026-12-08-bot-forms F3):
/// a card only under a bot's message, a plain line otherwise, and the whole
/// "fill in -> send -> summary row" path through the real controller.
class _Hub extends SignalRClient {
  _Hub() : super(baseUrl: 'http://unused', deviceId: 'alice');
  final sent = <String>[];
  @override
  Future<void> sendMessage(
    String recipientDeviceId,
    String encryptedBodyBase64, {
    String? messageId,
    bool silent = false,
  }) async => sent.add(recipientDeviceId);
}

class _Api extends ApiClient {
  _Api(this.peers) : super(baseUrl: 'http://unused');
  final List<TestDevice> peers;
  @override
  Future<Map<String, dynamic>> getKeyBundle(String id) =>
      peers.firstWhere((p) => p.id == id).keyBundle();
}

/// Lets the real-async database work and the drift watchers deliver, then
/// draws the result.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 300));
  }
}

void main() {
  final form = FormRequest(
    id: 'f',
    title: 'Lunch poll',
    fields: const [
      BotFormField(
        id: 'pick',
        label: 'Pick',
        type: FormFieldType.choice,
        options: ['pizza', 'sushi'],
        required: true,
      ),
    ],
    expiresAt: DateTime.now().toUtc().add(const Duration(hours: 1)),
  );

  Future<({_Hub hub, TestDevice alice})> pump(
    WidgetTester tester, {
    required bool isBot,
  }) async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final alice = (await tester.runAsync(() => TestDevice.create('alice')))!;
    final peer = (await tester.runAsync(() => TestDevice.create('peer')))!;
    final hub = _Hub();
    late ChatController chat;
    final contacts = ContactsController(database: alice.db);
    await tester.runAsync(() async {
      final db = alice.db;
      await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(id: 'peer', type: 'direct'));
      await db
          .into(db.contacts)
          .insert(
            ContactsCompanion.insert(
              deviceId: 'peer',
              userHandle: 'CT-PEER-0001',
              identityKey: Uint8List(0),
              addedAt: DateTime(2026),
              isBot: Value(isBot),
            ),
          );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              id: 'req',
              conversationId: 'peer',
              senderId: 'peer',
              body: Value(form.encode()),
              type: const Value(formMessageType),
              status: const Value('delivered'),
              createdAt: DateTime(2026, 1, 1, 10),
            ),
          );
      await contacts.loadContacts();
      chat = ChatController(
        database: db,
        signalRClient: hub,
        sessionManager: alice.sessions,
        inbox: MessageInboxService(
          database: db,
          sessionManager: alice.sessions,
          directory: () => alice.directory,
          incomingMessages: const Stream.empty(),
        ),
        apiClient: _Api([peer]),
        conversationId: 'peer',
        directory: alice.directory,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    final chats = ChatListController(database: alice.db);
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          Provider.value(value: alice.db),
          ChangeNotifierProvider<SignalRClient>.value(value: hub),
          ChangeNotifierProvider.value(value: contacts),
          ChangeNotifierProvider.value(value: chats),
          ChangeNotifierProvider.value(value: chat),
        ],
        child: localizedApp(home: const ChatScreen(contactId: 'peer')),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      chat.dispose();
      chats.dispose();
      contacts.dispose();
      hub.dispose();
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() async {
        await alice.close();
        await peer.close();
      });
    });
    return (hub: hub, alice: alice);
  }

  testWidgets('a bot form is a card; filling it in sends the answer to the '
      'bot and leaves a summary row', (tester) async {
    final r = await pump(tester, isBot: true);
    expect(find.text('Lunch poll'), findsOneWidget);
    expect(find.byType(FormCard), findsOneWidget);
    // The raw JSON never shows as text.
    expect(find.textContaining('"fields"'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('form-card-fill')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(FormScreen), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('form-field-pick-option-0')));
    await tester.tap(find.byKey(const ValueKey('form-submit')));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await settle(tester);
    expect(r.hub.sent, ['peer']);
    expect(find.text(l10nEn.formSummarySent('Lunch poll')), findsOneWidget);
    expect(find.text('Pick: pizza'), findsOneWidget);
  });

  testWidgets('declining sends a declined answer and the card says so', (
    tester,
  ) async {
    final r = await pump(tester, isBot: true);
    await tester.tap(find.byKey(const ValueKey('form-card-decline')));
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    await settle(tester);
    expect(r.hub.sent, ['peer']);
    expect(find.text(l10nEn.formSummaryDeclined('Lunch poll')), findsOneWidget);
    expect(find.text(l10nEn.formCardDeclined), findsOneWidget);
  });

  testWidgets('the same message from a person is a plain line, no card', (
    tester,
  ) async {
    await pump(tester, isBot: false);
    expect(find.byType(FormCard), findsNothing);
    expect(find.byKey(const ValueKey('form-card-fill')), findsNothing);
    expect(find.text(l10nEn.formNotFromBot('Lunch poll')), findsOneWidget);
  });
}

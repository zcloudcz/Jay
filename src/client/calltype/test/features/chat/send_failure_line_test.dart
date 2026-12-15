// The line under an own message that failed (spec
// 2026-12-15-send-reliability D5): a permanent failure says why and keeps
// the manual button; a transient one stays "sending" and says nothing.

import 'dart:async';

import 'package:calltype/core/network/signalr_client.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/chat_screen.dart';
import 'package:calltype/features/chat/message_inbox_service.dart';
import 'package:calltype/features/chat/message_sender.dart';
import 'package:calltype/features/chat/resend_service.dart';
import 'package:calltype/features/chat_list/chat_list_controller.dart';
import 'package:calltype/features/contacts/contacts_controller.dart';
import 'package:calltype_core/devices/device_directory.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../helpers/fake_multi_device_server.dart';
import '../../helpers/localized_app.dart';
import '../../helpers/test_device.dart';

const _phoneId = 'a0000000-0000-4000-8000-000000000001';
const _webId = 'a0000000-0000-4000-8000-000000000002';
const _bobId = 'b0000000-0000-4000-8000-000000000001';

/// A hub that fails every send with [error].
class _RejectingHub extends FakeHubClient {
  _RejectingHub(super.server, super.deviceId, this.error);
  final Object error;

  @override
  Future<void> sendDirectFanout(
    String recipientIdentityId,
    Map<String, String> encryptedPayloads, {
    required String messageId,
    bool silent = false,
  }) async => throw error;
}

void main() {
  /// Pumps the phone's chat with Bob after one send that failed with
  /// [error].
  Future<void> failedSend(WidgetTester tester, Object error) async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final server = FakeMultiDeviceServer();
    final phone = (await tester.runAsync(() => TestDevice.create(_phoneId)))!;
    final web = (await tester.runAsync(() => TestDevice.create(_webId)))!;
    final bob = (await tester.runAsync(() => TestDevice.create(_bobId)))!;
    for (final d in [phone, web, bob]) {
      server.add(d);
    }
    final alice = phone;
    final hub = _RejectingHub(server, alice.id, error);
    late ResendService resend;
    // Created inside runAsync: its internal locks must live in the real zone.
    late DeviceDirectory directory;
    late ChatController chat;
    await tester.runAsync(() async {
      directory = server.directoryFor(alice);
      await alice.db
          .into(alice.db.conversations)
          .insert(ConversationsCompanion.insert(id: bob.id, type: 'direct'));
      resend = ResendService(
        database: alice.db,
        sender: () => MessageSender(
          database: alice.db,
          signalRClient: hub,
          sessionManager: alice.sessions,
          apiClient: FakeDeviceApi(server),
          directory: directory,
        ),
        selfIdentityId: () => alice.id,
        // No automatic attempt during the test.
        timer: (_, _) => Timer(const Duration(days: 365), () {}),
      );
      chat = ChatController(
        database: alice.db,
        signalRClient: hub,
        sessionManager: alice.sessions,
        inbox: MessageInboxService(
          database: alice.db,
          sessionManager: alice.sessions,
          directory: () => directory,
          incomingMessages: const Stream.empty(),
        ),
        apiClient: FakeDeviceApi(server),
        conversationId: bob.id,
        directory: directory,
        resend: resend,
      );
      await chat.sendMessage('hey');
    });
    // Built after the awaited DB work: their drift watch streams use
    // fake-clock timers that would otherwise stall the transactions above.
    final contacts = ContactsController(database: alice.db);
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
        child: localizedApp(home: ChatScreen(contactId: bob.id)),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    await tester.pump();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      chat.dispose();
      resend.dispose();
      chats.dispose();
      contacts.dispose();
      hub.dispose();
      await tester.pump(const Duration(seconds: 1));
      await tester.runAsync(() async {
        await server.close();
        for (final d in [phone, web, bob]) {
          await d.close();
        }
      });
    });
  }

  testWidgets('a message the server refused says so under the bubble and '
      'keeps the manual button', (tester) async {
    await failedSend(
      tester,
      Exception('HubException: Invalid encrypted payload size'),
    );
    expect(find.text(l10nEn.chatSendFailRejected), findsOneWidget);
    expect(find.text(l10nEn.chatStatusFailedRetry), findsOneWidget);
    expect(find.text(l10nEn.chatStatusSendingRetry), findsNothing);
  });

  // Review 2: a background resend has no chat to show the redirect
  // notice, so the bubble itself must say it and offer the action.
  testWidgets('a message the business policy refused says so under the '
      'bubble and offers to open the business chat', (tester) async {
    await failedSend(
      tester,
      Exception('HubException: business_conversation_required'),
    );
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is Text &&
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('send-fail-') &&
            w.data == l10nEn.hubErrorBusinessConversationRequired,
      ),
      findsOneWidget,
    );
    expect(
      find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith(
              'send-fail-business-',
            ),
      ),
      findsOneWidget,
    );
    expect(find.text(l10nEn.chatStatusFailedRetry), findsOneWidget);
  });

  testWidgets('a message that failed because the connection dropped is '
      'shown as sending, without a reason and without "failed"', (
    tester,
  ) async {
    await failedSend(tester, StateError('Offline. Reconnect and retry.'));
    expect(find.text(l10nEn.chatStatusSendingRetry), findsOneWidget);
    expect(find.text(l10nEn.chatStatusFailedRetry), findsNothing);
    expect(find.text(l10nEn.chatSendFailRejected), findsNothing);
    expect(find.text(l10nEn.chatSendFailNotMember), findsNothing);
  });
}

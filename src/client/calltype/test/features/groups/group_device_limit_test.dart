import 'dart:typed_data';

import 'package:calltype/features/contacts/contacts_controller.dart';
import 'package:calltype/features/groups/group_create_screen.dart';
import 'package:calltype/features/groups/group_info_controller.dart';
import 'package:calltype/features/groups/group_info_screen.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/group_dtos.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import '../../helpers/localized_app.dart';

class _FullGroupApi extends ApiClient {
  _FullGroupApi() : super(baseUrl: 'http://unused');

  Never _reject(String path) {
    final request = RequestOptions(path: path);
    throw DioException.badResponse(
      statusCode: 409,
      requestOptions: request,
      response: Response(
        requestOptions: request,
        statusCode: 409,
        data: {'code': 'group_device_limit'},
      ),
    );
  }

  @override
  Future<Map<String, dynamic>> createGroup(
    String name,
    List<String> members, {
    String? organizationId,
  }) async => _reject('/groups');

  @override
  Future<void> addGroupMember(String groupId, String deviceId) async =>
      _reject('/groups/$groupId/members');

  @override
  Future<GroupDetails> getGroup(String groupId) async =>
      GroupDetails(groupId: groupId);

  @override
  Future<List<GroupMemberInfo>> getGroupMemberInfos(String groupId) async => [
    const GroupMemberInfo(deviceId: 'me', role: 'admin'),
  ];
}

void main() {
  for (final create in [true, false]) {
    testWidgets(
      create
          ? 'create explains the group device limit and keeps the selection'
          : 'add member explains the group device limit on a linked admin',
      (tester) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final api = _FullGroupApi();
        final contacts = ContactsController(database: db);
        late GroupInfoController info;
        await tester.runAsync(() async {
          await db
              .into(db.contacts)
              .insert(
                ContactsCompanion.insert(
                  deviceId: 'bob',
                  userHandle: 'CT-BOBB-1234',
                  identityKey: Uint8List(32),
                  addedAt: DateTime.utc(2026),
                ),
              );
          await contacts.loadContacts();
          if (!create) {
            await db
                .into(db.conversations)
                .insert(
                  ConversationsCompanion.insert(id: 'team', type: 'group'),
                );
            info = GroupInfoController(
              database: db,
              apiClient: api,
              groupId: 'team',
              selfDeviceId: 'web',
              selfIdentityId: 'me',
            );
            await info.load();
          }
        });
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              Provider.value(value: db),
              Provider<ApiClient>.value(value: api),
              ChangeNotifierProvider.value(value: contacts),
              if (!create) ChangeNotifierProvider.value(value: info),
            ],
            child: localizedApp(
              home: create
                  ? const GroupCreateScreen()
                  : const GroupInfoScreen(),
            ),
          ),
        );
        // Drain the screen's initial contact query before interacting.
        await tester.runAsync(() => db.select(db.contacts).get());
        await tester.pumpAndSettle();
        if (create) {
          await tester.enterText(find.byType(TextField).first, 'Team');
          await tester.tap(find.byType(CheckboxListTile));
          await tester.pump();
          await tester.tap(find.text(l10nEn.groupCreate));
        } else {
          await tester.tap(find.byKey(const ValueKey('group-add-member')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('CT-BOBB-1234'));
        }
        await tester.pumpAndSettle();
        expect(find.text(l10nEn.groupDeviceLimit), findsOneWidget);
        if (create) {
          expect(
            tester
                .widget<CheckboxListTile>(find.byType(CheckboxListTile))
                .value,
            isTrue,
          );
        }
        await tester.pumpWidget(const SizedBox());
        contacts.dispose();
        if (!create) {
          info.dispose();
          // Let drift finish cancelling the group and topic watches.
          await tester.pumpAndSettle();
        }
        await tester.runAsync(db.close);
      },
    );
  }
}

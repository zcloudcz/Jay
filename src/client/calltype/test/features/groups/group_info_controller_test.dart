// GroupInfoController state for 1.5.0 (spec
// 2026-12-17-any-device-management): admin rights by identity (C1) and the
// one naming rule of member lists (C3).

import 'package:calltype/features/groups/group_info_controller.dart';
import 'package:calltype/shared/models/member_names.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/group_dtos.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

const _group = 'group-1';
const _phone = 'phone-device';
const _web = 'web-device';
const _alice = 'alice-device';
const _bot = 'bot-device';
const _quiet = 'quiet-bot';

class _Api extends ApiClient {
  _Api({this.myRole = 'admin'}) : super(baseUrl: 'http://unused');
  final String myRole;

  @override
  Future<GroupDetails> getGroup(String groupId) async =>
      GroupDetails(groupId: groupId);

  @override
  Future<List<GroupMemberInfo>> getGroupMemberInfos(String groupId) async => [
    // The member row is the identity (the phone), never the companion.
    GroupMemberInfo(deviceId: _phone, displayName: 'Me', role: myRole),
    const GroupMemberInfo(
      deviceId: _alice,
      displayName: 'Alice Novak',
      userHandle: 'CT-ALIC-0001',
    ),
    const GroupMemberInfo(
      deviceId: _bot,
      displayName: 'Hermes',
      userHandle: 'CT-B0T0-0001',
      isBot: true,
    ),
    const GroupMemberInfo(
      deviceId: _quiet,
      displayName: ' ',
      userHandle: 'CT-B0T0-0002',
      isBot: true,
    ),
  ];
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDatabase db;

  setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  GroupInfoController controller({
    String self = _web,
    String identity = _phone,
    String myRole = 'admin',
  }) {
    final c = GroupInfoController(
      database: db,
      apiClient: _Api(myRole: myRole),
      groupId: _group,
      selfDeviceId: self,
      selfIdentityId: identity,
    );
    addTearDown(c.dispose);
    return c;
  }

  Future<void> contact(String id, String handle, String? name) => db
      .into(db.contacts)
      .insert(
        ContactsCompanion.insert(
          deviceId: id,
          userHandle: handle,
          displayName: Value(name),
          identityKey: Uint8List(0),
          addedAt: DateTime.utc(2026, 12, 17),
        ),
      );

  test('a companion of an admin is an admin (make admin, edit); a '
      'companion of a member is not', () async {
    final admin = controller();
    await admin.load();
    expect(admin.isAdmin, isTrue);
    final alice = admin.members.firstWhere((m) => m.deviceId == _alice);
    expect(admin.canMakeAdmin(alice), isTrue);
    expect(
      admin.isSelf(admin.members.firstWhere((m) => m.deviceId == _phone)),
      isTrue,
    );

    final member = controller(myRole: 'member');
    await member.load();
    expect(member.isAdmin, isFalse);
    expect(member.canMakeAdmin(alice), isFalse);

    final outsider = controller(self: 'x-device', identity: 'x-device');
    await outsider.load();
    expect(outsider.isAdmin, isFalse);

    // Review 13: the admin row names this very device, which is now a
    // companion of an identity without an admin row. Only the identity's
    // row gives rights on the server, so no admin controls here.
    final leftoverRow = controller(self: _phone, identity: 'other-primary');
    await leftoverRow.load();
    expect(leftoverRow.isAdmin, isFalse);
    expect(leftoverRow.canMakeAdmin(alice), isFalse);
  });

  test('names: my own name for the contact, else the profile name, else '
      'the handle; bots follow the same rule and the list is sorted by '
      'what is shown', () async {
    await contact(_alice, 'CT-ALIC-0001', 'Zuzka');
    await contact(_bot, 'CT-B0T0-0001', 'My helper');
    // A contact without a nickname changes nothing.
    await contact(_quiet, 'CT-B0T0-0002', null);
    final c = controller();
    await c.load();
    final by = {for (final m in c.members) m.deviceId: m};

    expect(c.nameOf(by[_alice]!), 'Zuzka');
    expect(c.profileNameOf(by[_alice]!), 'Alice Novak');
    expect(c.nameOf(by[_bot]!), 'My helper');
    expect(c.profileNameOf(by[_bot]!), 'Hermes');
    // No nickname and a blank profile name: the handle, never an empty row.
    expect(c.nameOf(by[_quiet]!), 'CT-B0T0-0002');
    expect(c.profileNameOf(by[_quiet]!), isNull);
    expect(c.nameOf(by[_phone]!), 'Me');
    // Admin first, then people, then bots; by the shown name inside.
    expect(c.members.map((m) => m.deviceId).toList(), [
      _phone,
      _alice,
      _quiet,
      _bot,
    ]);
  });

  test('MemberNames: case-insensitive ids, blank names ignored, the id as '
      'the last resort', () {
    final names = MemberNames({'ABC': ' Nick ', 'def': '  '});
    expect(names.nickname('abc'), 'Nick');
    expect(names.name('Abc', 'Profile'), 'Nick');
    expect(names.profileIfDifferent('abc', 'Profile'), 'Profile');
    expect(names.profileIfDifferent('abc', 'Nick'), isNull);
    expect(names.name('def', 'Profile'), 'Profile');
    expect(names.profileIfDifferent('def', 'Profile'), isNull);
    expect(names.name('def', ' '), isNull);
    expect(
      names.title(identityId: 'def', profileName: null, handle: 'CT-1'),
      'CT-1',
    );
    expect(names.title(identityId: 'def', handle: ''), 'def');
    expect(MemberNames.empty.title(identityId: 'x', profileName: 'P'), 'P');
  });
}

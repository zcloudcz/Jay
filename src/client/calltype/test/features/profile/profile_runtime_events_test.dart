import 'dart:async';
import 'package:calltype/features/profile/profile_runtime.dart';
import 'package:calltype/features/profile/profile_store.dart';
import 'package:calltype/features/profile/profile_groups.dart';
import 'package:calltype_core/network/api_client.dart';
import 'package:calltype/core/network/signalr_client.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import '../../helpers/fake_multi_device_server.dart';
import '../spaces/space_node.dart';

const owner = 'a0000000-0000-4000-8000-000000000001';
const group = 'b0000000-0000-4000-8000-000000000001';

class GroupHub extends SignalRClient {
  GroupHub() : super(baseUrl: 'http://unused', deviceId: owner);
  final events = StreamController<Map<String, dynamic>>.broadcast(sync: true);
  @override
  Stream<Map<String, dynamic>> get onGroupChanged => events.stream;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  test(
    'membership event persists discovery without a conversation and wipe drains it',
    () async {
      final server = FakeMultiDeviceServer();
      final node = await SpaceNode.create(server, owner, deviceService: true);
      final hub = GroupHub();
      ProfileStore.of(node.db, secrets: node.device.secureStorage);
      final runtime = ProfileRuntime(
        db: node.db,
        api: ApiClient(baseUrl: 'http://unused'),
        devices: node.devices!,
        sessions: node.device.sessions,
        hub: hub,
      );
      runtime.start();
      try {
        final persisted = node.db
            .select(node.db.backupState)
            .watch()
            .firstWhere(
              (rows) =>
                  rows.any((row) => row.key == '$profileGroupPrefix$group'),
            );
        hub.events.add({'groupId': 'invalid'});
        hub.events.add({'groupId': group});
        await persisted.timeout(const Duration(seconds: 2));
        expect(await node.db.select(node.db.conversations).get(), isEmpty);
        final hints = await (node.db.select(
          node.db.backupState,
        )..where((s) => s.key.like('$profileGroupPrefix%'))).get();
        expect(hints.map((r) => r.key), ['$profileGroupPrefix$group']);
        hub.events.add({'groupId': group});
        await runtime.quiesceForWipe();
        expect(await node.db.select(node.db.backupState).get(), isEmpty);
      } finally {
        await runtime.dispose();
        await hub.events.close();
        hub.dispose();
        await node.close();
        await server.close();
        await node.device.close();
      }
    },
  );
}

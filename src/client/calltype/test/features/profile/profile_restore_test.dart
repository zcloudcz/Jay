import 'dart:convert';

import 'package:calltype/features/backup/backup_controller.dart';
import 'package:calltype/features/backup/backup_import.dart';
import 'package:calltype/features/devices/device_service.dart'
    show companionOfKey;
import 'package:calltype/features/profile/profile_service.dart';
import 'package:calltype/features/profile/profile_store.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_device.dart';
import 'profile_runtime_test.dart' show Api, image;
import 'package:calltype/features/profile/profile_api.dart' show ProfileHead;

const sourceId = 'a0000000-0000-4000-8000-000000000001';
const targetId = 'b0000000-0000-4000-8000-000000000001';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late TestDevice source;
  late TestDevice target;
  late ProfileStore sourceStore;
  late ProfileStore targetStore;
  late ProfileService sourceService;
  late ProfileService targetService;
  late Api targetApi;
  late Map<String, dynamic> backup;

  setUp(() async {
    source = await TestDevice.create(sourceId);
    target = await TestDevice.create(targetId);
    // TestDevice models identity cryptography; archive provenance deliberately
    // reads the real persisted credential slot, as the application does.
    await source.secureStorage.setDeviceId(sourceId);
    await target.secureStorage.setDeviceId(targetId);
    sourceStore = ProfileStore.of(source.db, secrets: source.secureStorage);
    targetStore = ProfileStore.of(target.db, secrets: target.secureStorage);
    sourceService = ProfileService(
      store: sourceStore,
      api: Api(),
      self: () => sourceId,
    );
    targetApi = Api();
    targetService = ProfileService(
      store: targetStore,
      api: targetApi,
      self: () => targetId,
    );
    await sourceService.setPhoto(image());
    backup =
        jsonDecode(jsonEncode(await buildBackupData(source.db)))
            as Map<String, dynamic>;
  });
  tearDown(() async {
    sourceService.dispose();
    targetService.dispose();
    await source.close();
    await target.close();
  });

  test(
    'cloud restore adopts authenticated own photo with fresh binding and key',
    () async {
      final old = (await sourceService.own())!;
      expect(backup[profileBackupKey]['ownIdentity'], sourceId);
      await importBackup(target.db, backup);
      expect(await targetService.hasPending(), isTrue);
      await targetService.retryPending();
      final adopted = (await targetService.own())!;
      expect(adopted.grant.avatarId, isNot(old.grant.avatarId));
      expect(adopted.grant.key, isNot(old.grant.key));
      expect(await adopted.decrypt(targetId), await old.decrypt(sourceId));
      expect(await targetService.photo(targetId), isNotNull);
      expect(await targetService.hasPending(), isFalse);
      expect(targetApi.uploads, 1);
      expect(await target.db.select(target.db.messages).get(), isEmpty);
    },
  );

  test(
    'offline restore survives service restart and exact lost-reply retry',
    () async {
      await importBackup(target.db, backup);
      targetApi.beforeHead = () async => throw DioException(
        requestOptions: RequestOptions(path: '/profile/avatar'),
        type: DioExceptionType.connectionError,
      );
      await expectLater(
        targetService.retryPending(),
        throwsA(isA<DioException>()),
      );
      expect(await targetService.hasPending(), isTrue);
      targetService.dispose();
      targetService = ProfileService(
        store: targetStore,
        api: targetApi,
        self: () => targetId,
      );
      targetApi.beforeHead = null;
      targetApi.loseReply = true;
      await expectLater(targetService.retryPending(), throwsStateError);
      final candidate = await targetStore.read('pending:$targetId');
      await targetService.retryPending();
      expect((await targetService.own())!.toJson(), candidate);
      expect(targetApi.uploads, 1);
      expect(await targetService.hasPending(), isFalse);
    },
  );

  test(
    'new identity server removal and existing photo prevent adoption',
    () async {
      for (final head in [
        const ProfileHead(4, null),
        const ProfileHead(2, 'c0000000-0000-4000-8000-000000000001'),
      ]) {
        await targetStore.wipe();
        await importBackup(target.db, backup);
        targetApi.current = head;
        await targetService.retryPending();
        expect(await targetService.hasPending(), isFalse);
        expect(await targetService.own(), isNull);
        expect(targetApi.uploads, 0);
        expect(targetApi.current, head);
      }
    },
  );

  test(
    'peer records, old archives and history cannot request self adoption',
    () async {
      for (final mode in ['old', 'missing-own', 'history']) {
        await targetStore.wipe();
        final copy = jsonDecode(jsonEncode(backup)) as Map<String, dynamic>;
        if (mode == 'old') {
          (copy[profileBackupKey] as Map).remove('ownIdentity');
        }
        if (mode == 'missing-own') {
          copy[profileBackupKey]['ownIdentity'] = targetId;
        }
        await importBackup(target.db, copy, mergeContacts: mode == 'history');
        await targetService.retryPending();
        expect(await targetService.hasPending(), isFalse);
        expect(await targetService.own(), isNull);
        expect(targetApi.uploads, 0);
      }
    },
  );

  test('same identity archive retains original key without adoption', () async {
    await target.secureStorage.setDeviceId(sourceId);
    await importBackup(target.db, backup);
    expect(await targetStore.read('adopt:$sourceId'), isNull);
    expect(
      (await targetStore.record(sourceId))!.toJson(),
      (await sourceService.own())!.toJson(),
    );
    expect(targetApi.uploads, 0);
  });

  test(
    'companion archive records primary provenance, not companion id',
    () async {
      await source.db
          .into(source.db.backupState)
          .insertOnConflictUpdate(
            BackupStateCompanion.insert(key: companionOfKey, value: targetId),
          );
      final archive = await buildBackupData(source.db);
      expect((archive[profileBackupKey] as Map)['ownIdentity'], targetId);
      expect(await sourceStore.export(), isNot(contains('ownIdentity')));
    },
  );

  test('discarded or malformed own adoption never publishes later', () async {
    await importBackup(target.db, backup);
    await targetService.discardPending();
    await targetService.retryPending();
    expect(targetApi.uploads, 0);
    await targetStore.write('adopt:$targetId', {
      'owner': sourceId,
      'grant': null,
    });
    await targetService.retryPending();
    expect(await targetService.hasPending(), isFalse);
    expect(targetApi.uploads, 0);
  });
}

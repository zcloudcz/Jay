import 'dart:convert';
import 'package:calltype/features/profile/profile_api.dart';
import 'package:calltype/features/profile/profile_image.dart';
import 'package:calltype/features/profile/profile_service.dart';
import 'package:calltype/features/profile/profile_store.dart';
import 'package:calltype/features/profile/profile_types.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:calltype_core/storage/secret_store.dart';
import 'package:drift/native.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

const owner = 'a0000000-0000-4000-8000-000000000001';
const peer = 'b0000000-0000-4000-8000-000000000001';

class Secrets extends SecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

class Api implements ProfileApi {
  ProfileHead current = const ProfileHead(0, null);
  final objects = <String, Uint8List>{};
  int uploads = 0;
  int downloads = 0;
  bool loseReply = false;
  bool offline = false;
  bool conflict = false;
  @override
  Future<ProfileHead> head() async => current;
  @override
  Future<void> put(ProfileRecord record) async {
    if (offline) throw StateError('offline');
    if (conflict || record.grant.version <= current.version) {
      throw ProfileConflict();
    }
    uploads++;
    current = ProfileHead(record.grant.version, record.grant.avatarId);
    objects[record.grant.avatarId!] = record.ciphertext!;
    if (loseReply) {
      loseReply = false;
      throw StateError('reply lost');
    }
  }

  @override
  Future<void> remove(int version) async {
    if (offline) throw StateError('offline');
    if (version <= current.version) throw ProfileConflict();
    current = ProfileHead(version, null);
    objects.clear();
  }

  @override
  Future<Uint8List> fetch(String id) async {
    downloads++;
    return objects[id]!;
  }
}

Uint8List image() => img.encodePng(
  img.Image(width: 20, height: 30)..clear(img.ColorRgb8(20, 100, 200)),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDatabase db;
  late Secrets secrets;
  late ProfileStore store;
  late Api api;
  late ProfileService service;
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    secrets = Secrets();
    store = ProfileStore(db, secrets);
    api = Api();
    service = ProfileService(store: store, api: api, self: () => owner);
  });
  tearDown(() async {
    service.dispose();
    await db.close();
  });

  test('square JPEG strips GPS and camera metadata and validates pixels', () {
    final input = img.Image(width: 100, height: 60);
    input.exif.gpsIfd['GPSLatitudeRef'] = img.IfdValueAscii('N');
    input.exif.imageIfd['Model'] = img.IfdValueAscii('camera');
    final out = prepareProfileImageSync(img.encodeJpg(input));
    expect(validProfileJpeg(out), isTrue);
    expect(img.decodeJpg(out)!.exif.isEmpty, isTrue);
    expect(out.length, lessThanOrEqualTo(ProfileCipher.maxPlainBytes));
    expect(
      () => prepareProfileImageSync(Uint8List(16 * 1024 * 1024 + 1)),
      throwsFormatException,
    );
    expect(
      () => prepareProfileImageSync(Uint8List.fromList([1, 2, 3])),
      throwsFormatException,
    );
  });

  test(
    'records use a keychain key and authenticated encrypted database values',
    () async {
      await service.setPhoto(image());
      final record = (await service.own())!;
      final rows = await db.select(db.backupState).get();
      expect(rows, hasLength(1));
      expect(
        rows.single.value,
        isNot(contains(base64Encode(record.grant.key!))),
      );
      expect(rows.single.value, isNot(contains(record.grant.avatarId!)));
      expect(secrets.values.keys, contains(ProfileStore.wrappingKey));
      final reopened = ProfileStore(db, secrets);
      expect(
        (await reopened.record(owner))!.grant.encode(),
        record.grant.encode(),
      );
      await db
          .into(db.backupState)
          .insertOnConflictUpdate(
            BackupStateCompanion.insert(
              key: '${profileStorePrefix}record:$peer',
              value: rows.single.value,
            ),
          );
      await expectLater(reopened.record(peer), throwsA(isA<Exception>()));
    },
  );

  test(
    'publication survives a lost response and restart without re-upload',
    () async {
      api.loseReply = true;
      await expectLater(service.setPhoto(image()), throwsStateError);
      expect(await service.hasPending(), isTrue);
      expect(await service.own(), isNull);
      final restarted = ProfileService(
        store: ProfileStore(db, secrets),
        api: api,
        self: () => owner,
      );
      addTearDown(restarted.dispose);
      await restarted.retryPending();
      expect(api.uploads, 1);
      expect(await restarted.hasPending(), isFalse);
      expect((await restarted.own())!.grant.version, 1);
      expect(await restarted.photo(owner), isNotNull);
    },
  );

  test('offline candidate persists exactly and retry commits it', () async {
    api.offline = true;
    await expectLater(service.setPhoto(image()), throwsStateError);
    final candidate = await store.read('pending:$owner');
    api.offline = false;
    await service.retryPending();
    expect((await service.own())!.toJson(), candidate);
    expect(api.uploads, 1);
  });

  test('CAS never rebases a stale edit over another companion', () async {
    api.offline = true;
    await expectLater(service.setPhoto(image()), throwsStateError);
    api.current = const ProfileHead(2, peer);
    api.offline = false;
    await expectLater(service.retryPending(), throwsA(isA<ProfileConflict>()));
    expect(await service.hasPending(), isFalse);
    expect(await service.own(), isNull);
    expect(api.uploads, 0);
  });

  test(
    'replacement rotates key and removal retains a newer tombstone',
    () async {
      await service.setPhoto(image());
      final first = (await service.own())!;
      await service.setPhoto(image());
      final second = (await service.own())!;
      expect(second.grant.key, isNot(orderedEquals(first.grant.key!)));
      expect(second.grant.avatarId, isNot(first.grant.avatarId));
      await service.removePhoto();
      expect((await service.own())!.grant.version, 3);
      expect((await service.own())!.grant.removed, isTrue);
      expect(await service.photo(owner), isNull);
      expect(await service.receive(owner, first.grant.encode()), isFalse);
    },
  );

  test(
    'peer fetch authenticates, caches copies and does not create chat rows',
    () async {
      await service.setPhoto(image());
      final own = (await service.own())!;
      final targetDb = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(targetDb.close);
      final target = ProfileService(
        store: ProfileStore(targetDb, Secrets()),
        api: api,
        self: () => peer,
      );
      addTearDown(target.dispose);
      await target.receive(owner, own.grant.encode());
      final first = (await target.photo(owner))!;
      first[0] = 0;
      expect((await target.photo(owner))![0], 255);
      expect(api.downloads, 1);
      expect(await targetDb.select(targetDb.messages).get(), isEmpty);
      expect(await targetDb.select(targetDb.conversations).get(), isEmpty);
      target.clearCache();
      api.objects[own.grant.avatarId!] = Uint8List(30);
      expect(await target.photo(owner), isNull);
    },
  );

  test(
    'backup carries own ciphertext and peer descriptors, never pending or markers',
    () async {
      await service.setPhoto(image());
      await service.receive(peer, const ProfileGrant(version: 4).encode());
      await store.write('served:web', {'v': 1});
      await store.write('pending:$owner', {'not': 'a committed record'});
      final section = jsonDecode(jsonEncode(await store.export()));
      expect(jsonEncode(section), isNot(contains('served')));
      expect(jsonEncode(section), isNot(contains('pending')));
      final targetDb = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(targetDb.close);
      final target = ProfileStore(targetDb, Secrets());
      await target.import(section);
      expect(
        (await target.record(owner))!.grant.encode(),
        (await service.own())!.grant.encode(),
      );
      expect((await target.record(peer))!.grant.version, 4);
      await target.import({
        'v': 1,
        'records': [
          null,
          {},
          {'owner': 'bad'},
        ],
      });
      await target.import(null);
      await target.wipe();
      expect(await target.record(owner), isNull);
    },
  );
}

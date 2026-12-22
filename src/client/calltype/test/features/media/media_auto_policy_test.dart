import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:calltype/features/backup/backup_controller.dart';
import 'package:calltype/features/backup/backup_import.dart';
import 'package:calltype/features/media/media_auto_download.dart';
import 'package:calltype_core/media/media_info.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/native.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:flutter_test/flutter_test.dart';

MediaInfo policyInfo({
  MediaKind kind = MediaKind.image,
  int size = 1024,
  String mime = 'image/jpeg',
  String id = '11111111-2222-4333-8444-555555555555',
  DateTime? expiresAt,
}) => MediaInfo(
  id: id,
  kind: kind,
  name: 'picture.jpg',
  mime: mime,
  size: size,
  sha256: Uint8List(32),
  key: Uint8List(32),
  nonce: Uint8List(7),
  expiresAt: expiresAt ?? DateTime.utc(2030),
);

void main() {
  setUp(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  const policy = MediaAutoDownloadPolicy();
  final now = DateTime.utc(2026, 12, 22);
  test('policy matrix: defaults, overrides, sender class and kind limits', () {
    for (final conversation in MediaConversationKind.values) {
      for (final kind in MediaKind.values) {
        for (final override in [null, ...MediaAutoOverride.values]) {
          for (final own in [false, true]) {
            for (final strangers in [false, true]) {
              final result = policy.decide(
                policyInfo(kind: kind),
                conversation: conversation,
                now: now,
                override: override,
                ownMessage: own,
                settings: MediaAutoSettings(strangers: strangers),
              );
              final enabledKind =
                  kind == MediaKind.image || kind == MediaKind.voice;
              final senderAllowed =
                  conversation != MediaConversationKind.directStranger ||
                  own ||
                  strangers ||
                  override == MediaAutoOverride.auto;
              expect(
                result,
                enabledKind &&
                        senderAllowed &&
                        override != MediaAutoOverride.manual
                    ? MediaAutoDecision.auto
                    : MediaAutoDecision.manual,
                reason:
                    '$conversation $kind $override own=$own strangers=$strangers',
              );
            }
          }
        }
      }
    }
  });
  test('hard limits cannot be bypassed by automatic conversation override', () {
    MediaAutoDecision decide(
      MediaInfo info, {
      bool deleted = false,
      bool web = false,
      bool budget = true,
      MediaAutoSettings settings = const MediaAutoSettings(),
    }) => policy.decide(
      info,
      conversation: MediaConversationKind.group,
      now: now,
      override: MediaAutoOverride.auto,
      deleted: deleted,
      web: web,
      budgetAvailable: budget,
      settings: settings,
    );
    expect(decide(policyInfo(id: '')), MediaAutoDecision.manual);
    expect(decide(policyInfo(expiresAt: now)), MediaAutoDecision.manual);
    expect(decide(policyInfo(), deleted: true), MediaAutoDecision.manual);
    expect(decide(policyInfo(), budget: false), MediaAutoDecision.manual);
    expect(decide(policyInfo(mime: 'image/svg+xml')), MediaAutoDecision.manual);
    expect(decide(policyInfo(size: 10 * 1024 * 1024)), MediaAutoDecision.auto);
    expect(
      decide(policyInfo(size: 10 * 1024 * 1024 + 1)),
      MediaAutoDecision.manual,
    );
    expect(
      decide(policyInfo(kind: MediaKind.voice, size: 2 * 1024 * 1024)),
      MediaAutoDecision.auto,
    );
    expect(
      decide(policyInfo(kind: MediaKind.voice, size: 2 * 1024 * 1024 + 1)),
      MediaAutoDecision.manual,
    );
    expect(
      decide(policyInfo(), settings: const MediaAutoSettings(image: 0)),
      MediaAutoDecision.manual,
    );
    expect(
      decide(
        policyInfo(size: mediaMaxBytesWeb + 1),
        web: true,
        settings: const MediaAutoSettings(image: mediaMaxBytes),
      ),
      MediaAutoDecision.manual,
    );
    for (final mime in [
      'image/jpeg',
      'image/png',
      'image/webp',
      'image/gif',
      'IMAGE/PNG',
    ]) {
      expect(decide(policyInfo(mime: mime)), MediaAutoDecision.auto);
    }
  });

  test(
    'settings watcher adopts direct import writes without a restart',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final store = MediaAutoSettingsStore(db);
      addTearDown(db.close);
      addTearDown(store.dispose);
      final changed = Completer<void>();
      store.addListener(() {
        if (store.overrideFor('peer') == MediaAutoOverride.manual &&
            !changed.isCompleted) {
          changed.complete();
        }
      });
      store.start();
      await db
          .into(db.backupState)
          .insertOnConflictUpdate(
            BackupStateCompanion.insert(
              key: '${mediaAutoConversationPrefix}peer',
              value: 'manual',
            ),
          );
      await changed.future.timeout(const Duration(seconds: 5));
      expect(store.overrideFor('peer'), MediaAutoOverride.manual);
    },
  );

  test(
    'settings backup_state round trip, invalid fallback, additive archive restore',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final restored = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      addTearDown(restored.close);
      final store = MediaAutoSettingsStore(db);
      final target = MediaAutoSettingsStore(restored);
      addTearDown(store.dispose);
      addTearDown(target.dispose);
      await store.load();
      expect(store.global.image, 10 * 1024 * 1024);
      expect(store.overrideFor('peer'), isNull);
      await store.setGlobal(
        const MediaAutoSettings(image: 5 * 1024 * 1024, strangers: true),
      );
      await store.setOverride('peer', MediaAutoOverride.manual);
      await store.setOverride('group', MediaAutoOverride.auto);
      final archive =
          jsonDecode(jsonEncode(await buildBackupData(db)))
              as Map<String, dynamic>;
      final rows = archive[mediaAutoBackupKey] as List;
      expect(rows.length, 3);
      rows.addAll([
        {'key': 'unrelated-secret-key', 'value': 'manual'},
        {'key': mediaAutoGlobalKey, 'value': '{"v":99}'},
        {'key': '${mediaAutoConversationPrefix}bad', 'value': 'sometimes'},
        {'key': mediaAutoConversationPrefix, 'value': 'auto'},
        {'key': 1, 'value': 'auto'},
        null,
      ]);
      await target.setOverride('peer', MediaAutoOverride.auto);
      await importBackup(restored, archive);
      await target.load();
      expect(target.global.image, 5 * 1024 * 1024);
      expect(target.global.strangers, isTrue);
      expect(
        target.overrideFor('peer'),
        MediaAutoOverride.auto,
        reason: 'local wins',
      );
      expect(target.overrideFor('group'), MediaAutoOverride.auto);
      expect((await restored.select(restored.backupState).get()).length, 3);
      await target.setOverride('peer', null);
      expect(target.overrideFor('peer'), isNull);
      await restored
          .into(restored.backupState)
          .insertOnConflictUpdate(
            BackupStateCompanion.insert(
              key: mediaAutoGlobalKey,
              value: 'garbage',
            ),
          );
      await target.load();
      expect(target.global.image, 10 * 1024 * 1024);
      expect(MediaAutoSettings.tryDecode('{"v":1}'), isNull);
      // Old archives carry no preferences and must not clear current choices.
      archive.remove(mediaAutoBackupKey);
      await importBackup(restored, archive);
      expect(target.overrideFor('group'), MediaAutoOverride.auto);
      expect(AppDatabase.currentSchemaVersion, 11);
    },
  );
}

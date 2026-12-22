import 'package:calltype/features/chat/attachment_media.dart';
import 'package:calltype/features/media/indexed_upload_store.dart';
import 'package:calltype/features/sharing/composer_intake.dart';
import 'package:calltype/features/sharing/share_intake.dart';
import 'package:calltype_core/media/media_info.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:idb_shim/idb_client_memory.dart';
import '../profile/profile_runtime_test.dart' show Secrets;

void main() {
  test(
    'staging and native manifests normalize names before review and retry',
    () async {
      final secrets = Secrets();
      final store = IndexedUploadStore(idbFactoryMemory);
      final intake = ComposerIntake(store, secrets, 'me');
      addTearDown(intake.dispose);
      final gate = ShareGate()
        ..identity = 'me'
        ..resumed = true
        ..unlocked = true
        ..onboarded = true;
      final names = [
        'Report?.pdf',
        'CON',
        'nul.txt',
        'lPt9.pdf',
        'a:b|c*.txt',
        'evil\u202efdp.exe',
        'trailing. ',
        '.',
        ' ',
      ];
      await intake.stage(
        [
          for (final name in names)
            PickedMedia(
              name: name,
              length: () async => 3,
              read: () async => Uint8List.fromList([1, 2, 3]),
              openRead: () => Stream.value([1, 2, 3]),
            ),
        ],
        'chat',
        gate.capture(),
      );
      final payload = (await intake.pending()).single;
      expect(payload.items.map((f) => f.name), names.map(normalizeMediaName));
      expect(payload.items.first.name, 'Report_.pdf');
      expect(payload.items[1].name, '_CON');
      expect(payload.items.every((f) => isValidMediaName(f.name)), isTrue);
      for (final item in payload.items) {
        expect(await (await intake.open(item)).readAsBytes(), [1, 2, 3]);
      }
      // Native adapters use the same parser and cannot commit unretryable names.
      final native = SharedItem.parse({
        'path': '/private/item',
        'name': 'PRN.pdf',
        'size': 3,
        'mime': 'application/pdf',
      });
      expect(native.name, '_PRN.pdf');
      await intake.clear(payload.id);
      expect(await intake.pending(), isEmpty);
    },
  );

  test(
    'normalized names always satisfy shared media rules and are idempotent',
    () {
      for (final raw in [
        'CON.',
        'CON${'.' * 255}',
        '${'x' * 255}.',
        'x${' ' * 254}.',
        'a/b\\c',
        '\x00bad',
        'report.pdf',
        '...',
        'LPT0.foo',
      ]) {
        final name = normalizeMediaName(raw);
        expect(isValidMediaName(name), isTrue, reason: raw);
        expect(normalizeMediaName(name), name);
      }
    },
  );
}

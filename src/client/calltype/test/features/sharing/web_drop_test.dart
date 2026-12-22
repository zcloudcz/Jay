@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:calltype/features/chat/attachment_media.dart';
import 'package:calltype/features/media/indexed_upload_store.dart';
import 'package:calltype/features/sharing/composer_intake.dart';
import 'package:calltype/features/sharing/share_intake.dart';
import 'package:calltype/features/sharing/web_paste.dart';
import 'package:calltype_core/storage/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:idb_shim/idb_browser.dart';
import 'package:image_picker/image_picker.dart' show XFile;
import 'package:web/web.dart' as web;

class _Secrets extends SecretStore {
  String? value;
  @override
  Future<String?> read(String key) async => value;
  @override
  Future<void> write(String key, String data) async => value = data;
  @override
  Future<void> delete(String key) async => value = null;
}

void main() {
  const chunk = 1024 * 1024;
  XFile source(int size) {
    final bytes = Uint8List(size);
    for (var i = 0; i < size; i++) {
      bytes[i] = i % 251;
    }
    final url = web.URL.createObjectURL(web.Blob([bytes.toJS].toJS));
    addTearDown(() => web.URL.revokeObjectURL(url));
    return XFile(url, name: 'video clip.mp4', length: 1, mimeType: 'video/mp4');
  }

  test(
    'one source fetch for length, cancelled stream, retry and read',
    () async {
      const size = 5 * chunk + 37;
      final file = source(size);
      var requests = 0;
      final picked = pickedFile(
        file,
        load: (url) {
          requests++;
          return loadDropBlob(url);
        },
      );
      final first = picked.openRead().first;
      expect(await picked.length(), size);
      expect((await first).length, chunk);
      releaseDropUrls([file]);
      var offset = 0;
      await for (final data in picked.openRead()) {
        expect(data.length, inInclusiveRange(1, chunk));
        for (final byte in data) {
          if (byte != offset % 251) fail('wrong byte at $offset');
          offset++;
        }
      }
      expect(offset, size);
      expect((await picked.readAsBytes()).last, (size - 1) % 251);
      expect(requests, 1);
    },
  );

  test(
    'revoked and non-blob sources fail without falling back to XFile',
    () async {
      final file = source(3);
      releaseDropUrls([file]);
      final picked = pickedFile(file);
      await expectLater(picked.length(), throwsA(anything));
      await expectLater(picked.openRead().drain<void>(), throwsA(anything));
      await expectLater(picked.readAsBytes(), throwsA(anything));
      await expectLater(
        pickedFile(XFile('https://unused.invalid')).length(),
        throwsFormatException,
      );
    },
  );

  test('lock during blob staging clears partial chunks and manifest', () async {
    final secrets = _Secrets();
    final store = IndexedUploadStore(idbFactoryNative);
    final intake = ComposerIntake(store, secrets, 'me');
    addTearDown(intake.dispose);
    final gate = ShareGate()
      ..identity = 'me'
      ..onboarded = true
      ..resumed = true
      ..unlocked = true;
    final picked = pickedFile(source(3 * chunk));
    var chunks = 0;
    final interrupted = PickedMedia(
      name: picked.name,
      length: picked.length,
      read: () => fail('must stream'),
      openRead: () async* {
        await for (final bytes in picked.openRead()) {
          chunks++;
          yield bytes;
          gate.close();
          gate.unlocked = true;
        }
      },
    );
    await expectLater(
      intake.stage([interrupted], 'chat', gate.captureDrop()),
      throwsStateError,
    );
    expect(chunks, 2);
    expect(secrets.value, isNull);
    expect(await intake.pending(), isEmpty);
    final db = await idbFactoryNative.open('jay-media-v1');
    addTearDown(db.close);
    Future<int> records() =>
        db.transaction('uploads', 'readonly').objectStore('uploads').count();
    expect(await records(), 0);
    await intake.stage([picked], 'chat', gate.captureDrop());
    final payload = (await intake.pending()).single;
    expect(payload.items.single.size, 3 * chunk);
    expect(await records(), 4);
    final reopened = ComposerIntake(
      IndexedUploadStore(idbFactoryNative),
      secrets,
      'me',
    );
    addTearDown(reopened.dispose);
    final item = (await reopened.pending()).single.items.single;
    final staged = await reopened.open(item);
    expect((await staged.openRead().first).length, chunk);
    await reopened.clear(payload.id);
    expect(await records(), 0);
  });
}

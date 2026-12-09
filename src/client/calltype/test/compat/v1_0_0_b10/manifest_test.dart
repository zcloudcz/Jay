// The frozen 1.0.0 build 10 files must stay byte-identical to the release
// commit (acceptance of package S03). Hashes are checked on every run; the
// comparison with git itself runs when the release commit is in the clone
// (CI checkouts are shallow, so it may be skipped there, never the hashes).

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const _root = 'test/compat/v1_0_0_b10';

void main() {
  final manifest =
      jsonDecode(File('$_root/manifest.json').readAsStringSync())
          as Map<String, dynamic>;
  final commit = manifest['releaseCommit'] as String;
  final files = (manifest['files'] as Map).cast<String, dynamic>();

  test('manifest names the release commit of 1.0.0 build 10', () {
    expect(commit, matches(RegExp(r'^[0-9a-f]{40}$')));
    final readme = File('$_root/README.md').readAsStringSync();
    expect(readme, contains(commit));
  });

  test('every frozen file matches its release hash', () {
    final changed = <String>[];
    for (final entry in files.entries) {
      final file = File('$_root/${entry.key}');
      final sha = (entry.value as Map)['sha256'];
      if (!file.existsSync() ||
          sha256.convert(file.readAsBytesSync()).toString() != sha) {
        changed.add(entry.key);
      }
    }
    expect(changed, isEmpty, reason: 'Frozen files must never be edited');
  });

  test('no unlisted source file hides in the frozen tree', () {
    // Everything under frozen/ that is not in the manifest must be harness
    // code (harness/, pubspec, generated or build output), so a hand-made
    // "fix" cannot slip in next to the vendored files.
    final allowed = RegExp(
      r'^frozen/(\.gitignore'
      r'|calltype/(pubspec\.(yaml|lock)|analysis_options\.yaml|harness/.*'
      r'|lib/l10n/app_localizations(_en)?\.dart'
      r'|\.dart_tool/.*|build/.*|\.flutter-plugins.*)'
      r'|calltype_core/(lib/storage/database\.g\.dart|\.dart_tool/.*)'
      r'|calltype_protocol/\.dart_tool/.*)$',
    );
    final extra = <String>[];
    for (final entity in Directory(
      '$_root/frozen',
    ).listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final path = entity.path.substring(_root.length + 1);
      if (files.containsKey(path) || allowed.hasMatch(path)) continue;
      extra.add(path);
    }
    expect(extra, isEmpty);
  });

  test(
    'manifest hashes equal the files at the release commit (git)',
    () async {
      final probe = await Process.run('git', [
        'cat-file',
        '-e',
        '$commit^{commit}',
      ]);
      if (probe.exitCode != 0) {
        markTestSkipped('release commit not in this clone (shallow CI)');
        return;
      }
      final changed = <String>[];
      for (final entry in files.entries) {
        final source = (entry.value as Map)['source'] as String;
        final blob = await Process.run('git', [
          'show',
          '$commit:$source',
        ], stdoutEncoding: null);
        final sha = sha256.convert(blob.stdout as List<int>).toString();
        if (blob.exitCode != 0 || sha != (entry.value as Map)['sha256']) {
          changed.add(source);
        }
      }
      expect(changed, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

import 'dart:io';

import 'package:calltype/core/app_version.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('appVersion is the marketing version of pubspec.yaml', () {
    final version = RegExp(
      r'^version:\s*([0-9.]+)\+',
      multiLine: true,
    ).firstMatch(File('pubspec.yaml').readAsStringSync())!.group(1);
    expect(appVersion, version);
    expect(appVersion, matches(RegExp(r'^\d+\.\d+\.\d+$')));
  });
}

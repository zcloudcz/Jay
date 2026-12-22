/// The marketing version of this build, shown in Settings and written into
/// bug reports. WHY a constant and not a plugin: package_info_plus would be
/// one more native plugin on five platforms for one string.
/// `test/core/app_version_test.dart` fails when it differs from pubspec.yaml.
const appVersion = '1.10.0';

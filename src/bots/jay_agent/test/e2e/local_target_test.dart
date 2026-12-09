import 'package:test/test.dart';

import 'human_client.dart';

void main() {
  test('unset target skips live E2E without a default remote API', () {
    expect(checkedLocalApi(null), isNull);
  });

  for (final url in [
    'http://localhost:8080',
    'http://127.0.0.1:8080/',
    'http://[::1]:8080',
  ]) {
    test('accepts local target $url', () {
      expect(checkedLocalApi(url), url);
    });
  }

  for (final url in [
    '',
    'https://api.jaychat.app',
    'http://api.jaychat.app',
    'http://192.168.1.111:8080',
    'http://localhost.example.com:8080',
    'http://localhost@api.jaychat.app',
    'http://user:password@localhost:8080',
    'https://localhost:8080',
    'http://localhost:8080/remote',
    'http://localhost:8080?target=remote',
    'http://localhost:8080#remote',
  ]) {
    test('rejects unsafe target $url before registration', () {
      expect(() => checkedLocalApi(url), throwsArgumentError);
    });
  }
}

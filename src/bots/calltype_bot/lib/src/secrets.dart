import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'encrypted_file_store.dart';

/// Secrets a person typed into a form (spec 2026-12-08-bot-forms section 5):
/// API keys, passwords, one-time codes. They are never sent to a model and
/// never logged; this store keeps them for the bridge's named actions
/// (`${secret:name}`).
///
/// WHY a separate file with its own key: the identity store holds the bot's
/// keys, this one holds third-party credentials. The file key is derived from
/// `BOT_STORE_KEY` with HMAC-SHA256 and a fixed label, so one operator secret
/// protects both, but a leak of one ciphertext format never doubles as the
/// other. The file is AES-256-GCM like the identity store (one audited
/// framing) and, where the OS has file modes, 0600.
class BotSecrets {
  BotSecrets._(this._store, this._path);

  final EncryptedFileStore _store;
  final String _path;
  final _values = <String, String>{};

  static const _namesKey = '__names';

  /// A secret name: lower-case letters, digits, `_` and `-`, 1..64 chars.
  static final namePattern = RegExp(r'^[a-z0-9_-]{1,64}$');

  /// The name a form field's answer is saved under: `<formId>_<fieldId>`,
  /// lower-cased, characters outside the name alphabet become `_`.
  static String nameFor(String formId, String fieldId) {
    final raw = '${formId}_$fieldId'.toLowerCase().replaceAll(
      RegExp(r'[^a-z0-9_-]'),
      '_',
    );
    return raw.length <= 64 ? raw : raw.substring(0, 64);
  }

  /// Opens (or starts) the secrets file at [path]. Throws [StateError] when
  /// the file cannot be decrypted (wrong key): never an empty store, which
  /// would silently drop saved credentials.
  static Future<BotSecrets> open(String path, Uint8List storeKey) async {
    final derived = Uint8List.fromList(
      Hmac(sha256, storeKey).convert(utf8.encode('jay-bot-secrets-v1')).bytes,
    );
    final store = await EncryptedFileStore.open(path, derived);
    final secrets = BotSecrets._(store, path);
    final names = await store.read(_namesKey);
    if (names != null) {
      for (final n in (jsonDecode(names) as List).cast<String>()) {
        final v = await store.read('v:$n');
        if (v != null) secrets._values[n] = v;
      }
    }
    return secrets;
  }

  /// Saved names (never values).
  List<String> get names => (_values.keys.toList()..sort());

  bool has(String name) => _values.containsKey(name);

  /// The value of [name]; handle it as radioactive.
  String? get(String name) => _values[name];

  /// Saves [value] under [name] (replaces an older one).
  Future<void> put(String name, String value) async {
    if (!namePattern.hasMatch(name)) {
      throw ArgumentError.value(name, 'name', 'not a secret name');
    }
    _values[name] = value;
    await _store.write('v:$name', value);
    await _store.write(_namesKey, jsonEncode(names));
    await _restrict();
  }

  Future<void> remove(String name) async {
    if (_values.remove(name) == null) return;
    await _store.delete('v:$name');
    await _store.write(_namesKey, jsonEncode(names));
  }

  /// [text] with every saved value (4+ characters) replaced by
  /// `[secret:name]`: for output of an action that echoes its argument.
  String scrub(String text) {
    var result = text;
    // Longest first, so a value that contains another one is hidden whole.
    final entries = _values.entries.where((e) => e.value.length >= 4).toList()
      ..sort((a, b) => b.value.length.compareTo(a.value.length));
    for (final e in entries) {
      result = result.replaceAll(e.value, '[secret:${e.key}]');
    }
    return result;
  }

  /// Owner-only file mode where the OS has one; on Windows the directory
  /// ACL of the bot's folder applies (the setup script creates it for the
  /// service account only).
  Future<void> _restrict() async {
    if (Platform.isWindows) return;
    try {
      await Process.run('chmod', ['600', _path]);
    } on ProcessException {
      // No chmod binary (minimal container): the content is encrypted.
    }
  }
}

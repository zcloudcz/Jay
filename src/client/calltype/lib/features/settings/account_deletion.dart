import 'dart:convert';

import 'package:calltype_core/network/api_client.dart';
import 'package:calltype_core/network/user_safety_api.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/auth/app_lock.dart';
import '../../core/storage/secure_storage.dart';
import '../../l10n/l10n.dart';
import '../chat/message_inbox_service.dart' show MessageProcessingQueue;
import '../devices/device_service.dart';
import '../privacy/legal_links.dart';

/// Why the server refused an account deletion. Every one of them means
/// that NOTHING local was deleted, so the user can fix it and retry.
enum AccountDeletionError {
  wrongPassphrase,
  ownsOrganization,
  auditor,
  failed,

  /// A linked device holds space keys that its other devices were not all
  /// sent yet (1.6.0, V2b). Nothing was deleted, on the server or here.
  /// The user tries again (when another device is reachable) or deletes
  /// anyway ([AccountDeletionService.deleteEverything] `force`).
  keysNotHandedOver,
}

class AccountDeletionException implements Exception {
  const AccountDeletionException(this.error);
  final AccountDeletionError error;
}

/// Empties every drift table in one transaction, inside the message queue so
/// no inbox job writes between the deletes (spec 2026-11-14-go-live D12).
Future<void> wipeDatabase(AppDatabase db) =>
    MessageProcessingQueue.forDatabase(db).run(
      () => db.transaction(() async {
        for (final table in db.allTables) {
          await db.delete(table).go();
        }
      }),
    );

/// Secret store key: this device asked the server to delete it and has
/// not seen a clear answer yet. Written before the first request, deleted
/// when the server refused (nothing was deleted) and, with everything
/// else, by the local wipe after a success.
///
/// WHY (review 1 of 1.6.0): the server is asked first and the local data
/// goes after its answer. When the server deleted the device and the
/// answer was lost (connection cut, app killed), a linked device kept its
/// copy of the identity signing key: its stored list still names it, so
/// the start check keeps the copy, and a deleted device cannot sign in to
/// learn otherwise. With the marker the next start deletes the copy
/// ([resolveInterruptedDeletion]). It is in the secret store because the
/// database may be emptied before the secret store is.
const deletionPendingKey = 'ct_deletion_pending';

/// Start half of [deletionPendingKey]: deletes the identity key copy when
/// a deletion was left without an answer, then the marker. Fail closed:
/// the outcome is unknown, and a device that turns out to be still linked
/// only waits for the key to be sent again (identityKeyServedTtl), while
/// a deleted one must not keep it. A failing secret store keeps the
/// marker for the next start and never stops the start.
Future<void> resolveInterruptedDeletion({
  required SecureStorage storage,
  required Future<void> Function() clearIdentityKeyCopy,
}) async {
  try {
    if (await storage.read(deletionPendingKey) == null) return;
    await clearIdentityKeyCopy();
    await storage.delete(deletionPendingKey);
  } on Object {
    // See above.
  }
}

/// "Delete account" (spec 2026-11-14-go-live A1-A3, D10-D12): the server
/// first, then the local wipe. The local data is only wiped after the server
/// confirmed, so a refused or failed call leaves the app fully usable.
class AccountDeletionService {
  AccountDeletionService({
    required ApiClient api,
    required SecureStorage storage,
    required bool Function() isCompanion,
    required Future<void> Function() wipeLocal,
    Future<bool> Function()? keysHandedOver,
    Future<void> Function()? clearIdentityKeyCopy,
  }) : _api = api,
       _storage = storage,
       _isCompanion = isCompanion,
       _wipeLocal = wipeLocal,
       _keysHandedOver = keysHandedOver,
       _clearIdentityKeyCopy = clearIdentityKeyCopy;

  final ApiClient _api;
  final SecureStorage _storage;
  final bool Function() _isCompanion;
  final Future<void> Function() _wipeLocal;

  /// Runs the tracked push of every space and channel key this device
  /// holds to its own other devices and answers whether it ended complete
  /// (every own device was sent every key and the hub accepted it).
  ///
  /// WHY (1.6.0, V2b): a linked device that created a space while the
  /// phone was off holds the only copy of its key. Deleting the device
  /// then lost the space for good. The server now keeps what this device
  /// queued for its own identity, so "the hub accepted it" is enough: the
  /// phone collects it when it comes back.
  final Future<bool> Function()? _keysHandedOver;

  /// Deletes the copy of the identity signing key (C2) from the secret
  /// store, BEFORE the local wipe: the wipe empties every table first, so
  /// nothing would remember a copy it failed to reach afterwards.
  final Future<void> Function()? _clearIdentityKeyCopy;

  /// Throws [AccountDeletionException]. [passphrase] is required when the
  /// device is linked to an account (the server wants the auth key as proof).
  ///
  /// [force]: delete a linked device although its space keys could not all
  /// be handed to the other devices (the user was told and chose so).
  Future<void> deleteEverything({
    String? passphrase,
    bool force = false,
  }) async {
    final deviceId = await _storage.getDeviceId();
    if (deviceId == null) {
      throw const AccountDeletionException(AccountDeletionError.failed);
    }
    // Before ANYTHING is deleted, so a refusal leaves the app fully usable.
    // Only a linked device: a primary deletes the whole identity, there is
    // nobody left to hand a key to.
    final handedOver = _keysHandedOver;
    if (!force && handedOver != null && _isCompanion()) {
      bool complete;
      try {
        complete = await handedOver();
      } on Object {
        // Offline, or the own list could not be confirmed.
        complete = false;
      }
      if (!complete) {
        throw const AccountDeletionException(
          AccountDeletionError.keysNotHandedOver,
        );
      }
    }
    final accountId = await _storage.getAccountId();
    if (accountId != null && (passphrase == null || passphrase.isEmpty)) {
      throw const AccountDeletionException(
        AccountDeletionError.wrongPassphrase,
      );
    }
    // A marker that is already there belongs to an EARLIER attempt whose
    // outcome is still unknown (review 2 of 1.6.0): that attempt may have
    // deleted the device although its answer was lost. A refusal of this
    // retry (401 because the device is gone, 429) says nothing about it,
    // so it must not take that marker away; only a start that deletes the
    // identity key copy does (resolveInterruptedDeletion).
    final unresolved = await _storage.read(deletionPendingKey) != null;
    // Before the first request that can delete anything on the server.
    await _storage.write(deletionPendingKey, '1');
    if (accountId != null) {
      // Same derivation as registration and login (account_screen.dart).
      final authKey = sha256.convert(utf8.encode(passphrase!)).toString();
      try {
        await _api.deleteAccount(accountId, authKey);
      } on DioException catch (e) {
        final status = e.response?.statusCode;
        // 404: already gone (an earlier attempt that lost its answer).
        if (status != 404) {
          await _refused(e, unresolved);
          throw AccountDeletionException(switch (status) {
            403 => AccountDeletionError.wrongPassphrase,
            409 => AccountDeletionError.ownsOrganization,
            _ => AccountDeletionError.failed,
          });
        }
      }
      // The account is gone: a retry after a failed device step must not
      // ask the server about it again (it would answer 403).
      await _storage.delete('ct_account_id');
    }
    try {
      // D10: a primary deletes the whole identity, its companions included;
      // a companion can only delete itself.
      await _api.deleteDevice(deviceId, includeCompanions: !_isCompanion());
    } on DioException catch (e) {
      if (e.response?.statusCode != 404) {
        await _refused(e, unresolved);
        throw AccountDeletionException(
          apiErrorCode(e) == 'device_is_auditor'
              ? AccountDeletionError.auditor
              : AccountDeletionError.failed,
        );
      }
    }
    // Seed first (see the field). A failing secret store must not keep
    // the data of a deleted identity on the device: the wipe still runs,
    // it deletes the secret store again at its end, and a copy that
    // survives even that is deleted at the next start (no identity, or a
    // new one that is a primary: IdentitySigningKey.reconcile).
    try {
      await _clearIdentityKeyCopy?.call();
    } on Object {
      // See above.
    }
    await _wipeLocal();
  }

  /// A failed request: forgets [deletionPendingKey] when the server
  /// clearly refused (a 4xx answer: it deleted nothing). No answer at all
  /// or a server error can hide a deletion that went through, so the
  /// marker stays and the next start deletes the identity key copy.
  ///
  /// [unresolved]: an earlier attempt left the marker; it stays whatever
  /// this one was answered (see [deleteEverything]).
  Future<void> _refused(DioException e, bool unresolved) async {
    final status = e.response?.statusCode;
    if (unresolved || status == null || status >= 500) return;
    try {
      await _storage.delete(deletionPendingKey);
    } on Object {
      // Kept: the next start clears the copy, which is the safe side.
    }
  }
}

/// Re-authentication before the irreversible step (spec D11): true when the
/// app lock is off, or the user passed biometrics or the app PIN.
typedef DeletionReauth = Future<bool> Function(BuildContext context);

Future<bool> appLockReauth(BuildContext context) async {
  final AppLock lock;
  try {
    lock = context.read<AppLock>();
  } on ProviderNotFoundException {
    return true;
  }
  if (!await lock.isEnabled()) return true;
  if (!context.mounted) return false;
  final l10n = context.l10n;
  if (await lock.isBiometricEnabled() &&
      await lock.isBiometricAvailable() &&
      await lock.authenticateWithBiometrics(
        reason: l10n.deleteAccountUnlockReason,
      )) {
    return true;
  }
  if (!context.mounted) return false;
  final pin = await showDialog<String>(
    context: context,
    builder: (dialogContext) {
      var value = '';
      return AlertDialog(
        title: Text(l10n.appLockCurrentPinTitle),
        content: TextField(
          key: const ValueKey('delete-account-pin'),
          obscureText: true,
          keyboardType: TextInputType.number,
          maxLength: 6,
          autofocus: true,
          onChanged: (v) => value = v,
          onSubmitted: (v) => Navigator.of(dialogContext).pop(v),
          decoration: InputDecoration(
            labelText: l10n.appLockCurrentPinLabel,
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(l10n.commonCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(value),
            child: Text(l10n.appLockVerify),
          ),
        ],
      );
    },
  );
  if (pin == null) return false;
  final ok = await lock.verifyPin(pin);
  if (!ok && context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(l10n.appLockIncorrectPin)));
  }
  return ok;
}

/// Settings > Account > Delete account. Step 1 explains what is deleted;
/// step 2 (after the app lock check) asks for the own handle and, for a
/// registered device, the passphrase.
class DeleteAccountScreen extends StatefulWidget {
  const DeleteAccountScreen({super.key, this.reauth = appLockReauth});

  final DeletionReauth reauth;

  @override
  State<DeleteAccountScreen> createState() => _DeleteAccountScreenState();
}

class _DeleteAccountScreenState extends State<DeleteAccountScreen> {
  String _handle = '';
  bool _registered = false;
  bool _confirming = false;
  bool _busy = false;
  String _typed = '';
  String _passphrase = '';
  AccountDeletionError? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final storage = context.read<SecureStorage>();
    final handle = await storage.read('ct_user_handle');
    final account = await storage.getAccountId();
    if (!mounted) return;
    setState(() {
      _handle = handle ?? '';
      _registered = account != null;
    });
  }

  bool get _handleMatches =>
      _handle.isNotEmpty &&
      _typed.trim().toUpperCase() == _handle.trim().toUpperCase();

  bool get _canDelete =>
      !_busy && _handleMatches && (!_registered || _passphrase.isNotEmpty);

  Future<void> _continue() async {
    if (!await widget.reauth(context) || !mounted) return;
    setState(() => _confirming = true);
  }

  Future<void> _delete({bool force = false}) async {
    if (!_canDelete) return;
    final service = context.read<AccountDeletionService>();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // On success the service wipes the app and opens onboarding; this
      // screen is gone by then.
      await service.deleteEverything(
        passphrase: _registered ? _passphrase : null,
        force: force,
      );
    } on AccountDeletionException catch (e) {
      if (mounted) setState(() => _error = e.error);
    } catch (_) {
      if (mounted) setState(() => _error = AccountDeletionError.failed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _errorText(
    AppLocalizations l10n,
    AccountDeletionError error,
  ) => switch (error) {
    AccountDeletionError.wrongPassphrase => l10n.deleteAccountWrongPassphrase,
    AccountDeletionError.ownsOrganization => l10n.deleteAccountOwnsOrganization,
    AccountDeletionError.auditor => l10n.deleteAccountAuditor,
    AccountDeletionError.failed => l10n.deleteAccountFailed,
    AccountDeletionError.keysNotHandedOver =>
      l10n.deleteAccountKeysNotHandedOver,
  };

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final handoverFailed = _error == AccountDeletionError.keysNotHandedOver;
    final companion = context.watch<DeviceService?>()?.isCompanion ?? false;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.deleteAccountTitle)),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Card(
            color: theme.colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                // A companion deletes itself, not the primary or its peers.
                companion
                    ? l10n.deleteAccountCompanionNote
                    : l10n.deleteAccountBody(_handle),
                key: const ValueKey('delete-account-body'),
                style: TextStyle(color: theme.colorScheme.onErrorContainer),
              ),
            ),
          ),
          const SizedBox(height: 24),
          if (!_confirming)
            FilledButton(
              key: const ValueKey('delete-account-continue'),
              style: FilledButton.styleFrom(
                backgroundColor: theme.colorScheme.error,
                foregroundColor: theme.colorScheme.onError,
              ),
              onPressed: _continue,
              child: Text(l10n.deleteAccountContinue),
            )
          else ...[
            TextField(
              key: const ValueKey('delete-account-handle'),
              enabled: !_busy,
              autocorrect: false,
              onChanged: (v) => setState(() => _typed = v),
              decoration: InputDecoration(
                labelText: l10n.deleteAccountConfirmLabel(_handle),
                border: const OutlineInputBorder(),
              ),
            ),
            if (_registered) ...[
              const SizedBox(height: 16),
              TextField(
                key: const ValueKey('delete-account-passphrase'),
                enabled: !_busy,
                obscureText: true,
                onChanged: (v) => setState(() => _passphrase = v),
                decoration: InputDecoration(
                  labelText: l10n.deleteAccountPassphraseLabel,
                  border: const OutlineInputBorder(),
                ),
              ),
            ],
            const SizedBox(height: 24),
            if (_error case final error?) ...[
              Text(
                _errorText(l10n, error),
                key: const ValueKey('delete-account-error'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
              const SizedBox(height: 16),
            ],
            if (handoverFailed) ...[
              OutlinedButton(
                onPressed: _canDelete ? _delete : null,
                child: Text(l10n.commonRetry),
              ),
              const SizedBox(height: 8),
            ],
            FilledButton(
              key: const ValueKey('delete-account-confirm'),
              style: FilledButton.styleFrom(
                backgroundColor: theme.colorScheme.error,
                foregroundColor: theme.colorScheme.onError,
              ),
              onPressed: _canDelete
                  ? () => _delete(force: handoverFailed)
                  : null,
              child: _busy
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(
                      handoverFailed
                          ? l10n.deleteAccountAnyway
                          : companion
                          ? l10n.commonDelete
                          : l10n.deleteAccountConfirm,
                    ),
            ),
          ],
          const SizedBox(height: 24),
          // The same steps without the app (Google's Data safety URL).
          const LegalPageTile(page: LegalPage.deleteAccount),
        ],
      ),
    );
  }
}

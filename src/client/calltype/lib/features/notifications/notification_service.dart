import 'dart:async';

import 'package:calltype_core/messaging/thread.dart' show threadEventMessageType;

import 'package:calltype_core/network/channel_dtos.dart' show ChannelPostDto;
import 'package:calltype_core/network/group_dtos.dart' show MuteMode;
import 'package:flutter/foundation.dart';

import 'package:calltype_core/network/api_client.dart';
import '../../core/network/push_service.dart';
import 'package:calltype_core/storage/database.dart';
import '../../l10n/l10n.dart';
import '../chat/attachment.dart';
import '../chat/polls.dart' show PollPayload, pollMessageType;
import '../forms/form_summary.dart' show formMessageType, formSummaryMessageType;
import '../chat/reactions.dart' show AppliedReaction;
import '../media/media_message.dart';
import '../threads/thread_notifications.dart';
import 'local_notifier.dart';
import 'notification_content.dart';

/// Small key-value store for the notification settings (SecureStorage in the
/// app, a map in tests).
abstract class NotificationPrefsStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

/// Names and facts the notification texts need, read from the local
/// database / controllers. A seam so the service is testable without drift.
abstract class NotificationDirectory {
  /// "Me": messages from this identity (another own device) never notify.
  String? get selfIdentityId;

  /// Whether [conversationId] is a group and its display name (group name,
  /// or the contact's name / handle for a 1:1).
  Future<({bool group, String? title})> conversation(String conversationId);

  /// A contact's display name (or handle) and bot flag. `isBot` null =
  /// UNKNOWN (no contact row and the server could not be asked). WHY not
  /// false (review 3 of 1.8.0): a chat muted "bots only" then showed a
  /// muted bot's text whenever the profile lookup failed.
  Future<({String? name, bool? isBot})> contact(String identityId);

  /// The identity (primary device) a device belongs to: the 1:1 id a call
  /// notification opens.
  Future<String> identityOfDevice(String deviceId);

  String? channelName(String channelId);
}

/// What the Settings screen shows (spec section 2: permission denied / not
/// configured / active, plus the states around them).
enum NotificationState {
  /// The user turned notifications off.
  off,

  /// No notification support at all (old browser).
  unsupported,

  /// The OS / browser permission was refused.
  permissionDenied,

  /// Permission never asked yet; needs the "Allow" button (web always,
  /// mobile only if the automatic prompt was skipped).
  permissionRequired,

  /// Local notifications work; this platform has no server push (desktop).
  localOnly,

  /// Local notifications work; the server push is not available in this
  /// build / browser / server (no Firebase config, no APNs entitlement, no
  /// VAPID key).
  pushNotConfigured,

  /// Local notifications work; push registration not done yet (offline).
  pushPending,

  /// Local notifications and server push work.
  active,
}

/// What became of one message or reaction handed to the service (spec
/// 2026-12-19-background-sync, "withdraw only on proof").
enum NotificationOutcome {
  /// The platform took a notification for it.
  shown,

  /// A rule decided there is nothing to show (mute, own message, a thread
  /// nobody follows, the chat is open, notifications off).
  suppressed,

  /// Nothing is known: a lookup, the text or the platform failed. Whoever
  /// asked must NOT take this for "nothing to show".
  failed,
}

/// Local notifications for messages, calls and channel posts, the server
/// push registration and the notification settings (spec 2026-11-06, N1 and
/// section 2). Lives app-wide (main.dart) like the inbox: notifications are
/// needed whichever screen is open.
class NotificationService extends ChangeNotifier {
  NotificationService({
    required LocalNotifier notifier,
    required NotificationPrefsStore prefs,
    required AppLocalizations Function() strings,
    required NotificationDirectory directory,
    required String? Function() currentPath,
    required bool Function() appFocused,
    required void Function(String route) openRoute,
    required MuteMode Function(String conversationId) muteOf,
    ApiClient? apiClient,
    PushProvider? pushProvider,
    String? Function()? deviceId,
    String? Function()? locale,
    void Function(Map<String, String> data)? onForegroundPush,
    bool ringCalls = false,
    VoipTokenSource? voip,
    PushSealing? pushSealing,
    Future<bool> Function()? contentLocked,
    bool Function()? mutesKnown,
  }) : _notifier = notifier,
       _contentLocked = contentLocked,
       _mutesKnown = mutesKnown,
       _prefs = prefs,
       _strings = strings,
       _directory = directory,
       _currentPath = currentPath,
       _appFocused = appFocused,
       _openRoute = openRoute,
       _muteOf = muteOf,
       _api = apiClient,
       _pushProvider = pushProvider,
       _deviceId = deviceId ?? (() => null),
       _locale = locale ?? (() => null),
       _onForegroundPush = onForegroundPush,
       _ringCalls = ringCalls,
       _voip = voip,
       _pushSealing = pushSealing;

  final LocalNotifier _notifier;
  final NotificationPrefsStore _prefs;
  final AppLocalizations Function() _strings;
  final NotificationDirectory _directory;
  final String? Function() _currentPath;
  final bool Function() _appFocused;
  final void Function(String route) _openRoute;
  final MuteMode Function(String conversationId) _muteOf;
  final ApiClient? _api;
  final PushProvider? _pushProvider;
  final String? Function() _deviceId;
  final String? Function() _locale;
  final void Function(Map<String, String> data)? _onForegroundPush;
  final bool _ringCalls;
  final VoipTokenSource? _voip;

  /// Private push (arch-private-push.md 6.1); null = legacy registration.
  final PushSealing? _pushSealing;

  /// Whether the app lock (PIN) is set. Then a message notification names
  /// nobody and shows no text, whatever the preview setting says (spec
  /// 2026-12-19-background-sync, notification rules): the user locked the
  /// app, so the lock screen must not show what the app hides.
  final Future<bool> Function()? _contentLocked;

  /// False while the mute cache behind `muteOf` was never filled (no
  /// answer of `GET /mutes`, no stored snapshot). Asked only during a push
  /// sync ([replacingServerPush]): that run fetches the queued messages of
  /// EVERY chat, so an empty cache read as "nothing is muted" would show a
  /// muted chat's text (review 2 of 1.8.0). Unknown = outcome `failed`,
  /// nothing shown, the generic notification stays.
  final bool Function()? _mutesKnown;

  /// True while a push sync on Android replaces the generic notifications
  /// the OS showed (headless run, or the hand-over to the living app).
  /// Three rules hang on it, all read when a message ENTERS the service:
  ///  - no sound: the generic notification already alerted (a living app
  ///    in the background alerted twice per message before);
  ///  - the generic one is not cancelled per message but collected, and
  ///    [settleServerPushes] removes it once the run is known to be
  ///    complete. Cancelled at once, an older message that was shown took
  ///    away the alert for a newer one of the same chat that then failed
  ///    or did not fit the budget;
  ///  - unknown mutes show nothing (see [_mutesKnown]).
  bool replacingServerPush = false;

  /// Chats whose generic notification waits for [settleServerPushes],
  /// lower case -> the spelling to cancel.
  final _deferredServerPush = <String, String>{};

  /// True while a push wake runs on iOS: the APNs alert for these very
  /// messages is already on screen and made the sound, a local one next
  /// to it would be a duplicate (iOS cannot remove a delivered push).
  bool suppressMessages = false;

  // -- Outcomes -----------------------------------------------------------
  // WHY the service counts them itself: in the app the inbox's streams
  // call onMessage without waiting, so a push sync that wants to know
  // whether the generic notification may go has no result to look at.
  int _outcomeSeq = 0;
  int _lastFailure = 0;
  final _shownSeq = <String, int>{};
  final _inFlight = <Future<NotificationOutcome>>{};

  /// A point in the outcome history, for [failedSince] / [shownSince].
  int get outcomeMark => _outcomeSeq;

  /// A message or reaction ended [NotificationOutcome.failed] after [mark].
  bool failedSince(int mark) => _lastFailure > mark;

  /// A notification of [conversationId] was shown after [mark].
  bool shownSince(int mark, String conversationId) =>
      (_shownSeq[conversationId.toLowerCase()] ?? 0) > mark;

  /// Completes when no message or reaction is being worked on.
  Future<void> settled() async {
    while (_inFlight.isNotEmpty) {
      await Future.wait(_inFlight.toList());
    }
  }

  Future<NotificationOutcome> _tracked(
    String conversationId,
    Future<NotificationOutcome> Function() body,
  ) {
    late final Future<NotificationOutcome> run;
    run = () async {
      NotificationOutcome outcome;
      try {
        outcome = await body();
      } on Object {
        outcome = NotificationOutcome.failed;
      }
      final seq = ++_outcomeSeq;
      if (outcome == NotificationOutcome.failed) _lastFailure = seq;
      if (outcome == NotificationOutcome.shown) {
        _shownSeq[conversationId.toLowerCase()] = seq;
      }
      return outcome;
    }();
    _inFlight.add(run);
    unawaited(run.whenComplete(() => _inFlight.remove(run)));
    return run;
  }

  Future<bool> _locked() async {
    final locked = _contentLocked;
    if (locked == null) return false;
    try {
      return await locked();
    } on Object {
      // An unreadable secret store must not turn into a shown preview.
      return true;
    }
  }

  /// How the alert token is registered right now (sealed through the
  /// gateway or standard), for the settings surface (package S30).
  PushTransport get pushTransport =>
      _push?.alertTransport ?? PushTransport.none;

  PushTransport get voipTransport =>
      _push?.voipTransport ?? PushTransport.none;
  bool get hasVoipPush => _voip != null;

  static const _keyEnabled = 'ct_notifications_enabled';
  static const _keyPreviews = 'ct_notifications_previews';
  static const _keyAsked = 'ct_notifications_permission_asked';
  static const _keyBannerDismissed = 'ct_notifications_banner_dismissed';

  // Spec defaults: notifications on, previews on.
  bool _enabled = true;
  bool _previews = true;
  bool _asked = false;
  bool _bannerDismissed = false;
  bool _supported = true;

  /// A push wake could not read the settings: whether the user wants
  /// notifications or previews is unknown, so nothing is shown and every
  /// outcome is `failed` (the generic notification of the push stays).
  bool _settingsUnknown = false;
  NotifierPermission _permission = NotifierPermission.notDetermined;
  PushService? _push;
  Future<void>? _registering;
  final _subscriptions = <StreamSubscription<Object?>>[];
  NotificationTarget? _ringing;

  /// Number of the latest ring (1:1 or group) or of its end.
  int _ringEpoch = 0;
  bool _disposed = false;

  bool get enabled => _enabled;
  bool get previews => _previews;
  NotifierPermission get permission => _permission;
  PushStatus get pushStatus => _push?.status ?? PushStatus.idle;
  bool get hasServerPush => _pushProvider != null;

  /// Web only (permission needs a click): the one-time "turn on" banner.
  bool get showPermissionBanner =>
      _supported &&
      _enabled &&
      !_bannerDismissed &&
      _notifier.permissionNeedsUserGesture &&
      _permission == NotifierPermission.notDetermined;

  NotificationState get state {
    if (!_enabled) return NotificationState.off;
    if (!_supported || _permission == NotifierPermission.unsupported) {
      return NotificationState.unsupported;
    }
    if (_permission == NotifierPermission.notDetermined) {
      return NotificationState.permissionRequired;
    }
    if (_permission == NotifierPermission.denied) {
      // Android/iOS report "not enabled" before the first prompt too; only
      // after we asked is it really a refusal.
      return _asked || _notifier.permissionNeedsUserGesture
          ? NotificationState.permissionDenied
          : NotificationState.permissionRequired;
    }
    if (_pushProvider == null) return NotificationState.localOnly;
    return switch (pushStatus) {
      PushStatus.registered => pushTransport == PushTransport.none
          ? NotificationState.pushPending
          : NotificationState.active,
      PushStatus.idle => NotificationState.pushPending,
      PushStatus.permissionDenied => NotificationState.permissionDenied,
      PushStatus.unsupported => NotificationState.localOnly,
      PushStatus.notConfigured => NotificationState.pushNotConfigured,
    };
  }

  /// Loads the settings, prepares the platform and starts listening for
  /// taps. Never throws: notifications are best effort.
  Future<void> start() async {
    _enabled = await _readBool(_keyEnabled, true);
    // Fail closed: an unreadable store must not turn previews back on.
    _previews = await _readBool(_keyPreviews, true, unreadable: false);
    _asked = await _readBool(_keyAsked, false);
    _bannerDismissed = await _readBool(_keyBannerDismissed, false);
    try {
      final l10n = _strings();
      await _notifier.initialize(
        NotificationChannelNames(
          messages: l10n.notificationChannelMessages,
          calls: l10n.notificationChannelCalls,
          channels: l10n.notificationChannelChannels,
          openAction: l10n.notificationOpenAction,
        ),
      );
      _permission = await _notifier.permission();
    } catch (_) {
      // Plugin missing on this platform / build: the app works without.
      _supported = false;
      _permission = NotifierPermission.unsupported;
    }
    _subscriptions.add(_notifier.taps.listen(openFromData));
    try {
      final launch = await _notifier.takeLaunchTap();
      if (launch != null) openFromData(launch);
    } catch (_) {}
    final push = _ensurePush();
    if (push != null) unawaited(push.startOpening());
    _changed();
  }

  /// The part of [start] a push wake without the app needs (Android
  /// background isolate): settings, platform channels, permission. No tap
  /// handling, no launch tap, no push registration: those belong to the
  /// running app.
  Future<void> prepareForBackground() async {
    // Fail closed (review 1 of 1.8.0): the defaults are "on", and a secret
    // store that throws right now would have shown the text of a user who
    // turned previews off.
    try {
      final enabled = await _prefs.read(_keyEnabled);
      final previews = await _prefs.read(_keyPreviews);
      _enabled = enabled == null || enabled == 'true';
      _previews = previews == null || previews == 'true';
      _settingsUnknown = false;
    } on Object {
      _settingsUnknown = true;
      _previews = false;
    }
    try {
      final l10n = _strings();
      await _notifier.initialize(
        NotificationChannelNames(
          messages: l10n.notificationChannelMessages,
          calls: l10n.notificationChannelCalls,
          channels: l10n.notificationChannelChannels,
          openAction: l10n.notificationOpenAction,
        ),
      );
      _permission = await _notifier.permission();
    } catch (_) {
      _supported = false;
      _permission = NotifierPermission.unsupported;
    }
  }

  /// Called on every (re)connect of the hub: the device is surely
  /// registered then (also right after onboarding), so this is the moment
  /// for the one automatic permission prompt on mobile and for (re)registering
  /// the push token (a failed PUT is retried this way).
  Future<void> onConnected() async {
    if (!_enabled || !_supported) return;
    if (_permission != NotifierPermission.granted &&
        !_asked &&
        !_notifier.permissionNeedsUserGesture) {
      await _request();
    }
    await _registerPush();
  }

  /// The user tapped "Allow" (Settings or the banner): a user gesture, so
  /// this is also the only place the web prompt may come from.
  Future<void> requestPermission() async {
    await _request();
    await _registerPush();
  }

  /// Re-reads the OS permission (the user may have changed it in the system
  /// settings meanwhile) and registers push once it is granted. Called when
  /// the settings screen opens and when the app comes back to the
  /// foreground.
  Future<void> refreshPermission() async {
    if (!_supported) return;
    try {
      _permission = await _notifier.permission();
    } catch (_) {
      return;
    }
    _changed();
    if (_permission == NotifierPermission.granted &&
        pushTransport == PushTransport.none) {
      await _registerPush();
    }
  }

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    await _prefs.write(_keyEnabled, '$value');
    _changed();
    if (value) {
      if (_permission != NotifierPermission.granted) await _request();
      await _registerPush();
    } else {
      // Contract 1.1: DELETE so the server stops pushing to this device.
      await _registering;
      if (!_enabled) await _push?.unregister();
      _changed();
    }
  }

  Future<void> setPreviews(bool value) async {
    _previews = value;
    await _prefs.write(_keyPreviews, '$value');
    _changed();
  }

  Future<void> dismissBanner() async {
    _bannerDismissed = true;
    await _prefs.write(_keyBannerDismissed, 'true');
    _changed();
  }

  /// Settings "test notification". False when nothing could be shown.
  Future<bool> showTest() async {
    if (_permission != NotifierPermission.granted) return false;
    final l10n = _strings();
    try {
      await _notifier.show(
        LocalNotification(
          target: null,
          title: 'Jay',
          body: l10n.notificationsTestBody,
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Opens what a notification (local or server push) points at.
  void openFromData(Map<String, Object?> data) {
    _openRoute(NotificationTarget.routeFor(data));
  }

  // -- Events -------------------------------------------------------------------

  /// A message the inbox just stored (decrypted, persisted).
  ///
  /// [thread] is the inbox's decision for a thread message
  /// (arch-threads.md section 4): a thread message shows only when the
  /// decision says so (participation, `notify`). A thread message without
  /// a decision stays quiet.
  Future<NotificationOutcome> onMessage(
    Message message, {
    ThreadNotificationDecision? thread,
  }) {
    // Read now, not after the lookups: the run that set it may be over
    // by then, and this message still belongs to it.
    final sync = replacingServerPush;
    return _tracked(
      message.conversationId,
      () => _onMessage(message, thread, sync),
    );
  }

  Future<NotificationOutcome> _onMessage(
    Message message,
    ThreadNotificationDecision? thread,
    bool sync,
  ) async {
    const suppressed = NotificationOutcome.suppressed;
    // A call-event is a log line, a tombstone has nothing to show.
    if (message.deleted || message.type == 'call-event') return suppressed;
    if (message.type == threadEventMessageType) return suppressed;
    if (message.threadRootId != null && !(thread?.show ?? false)) {
      return suppressed;
    }
    if (suppressMessages) return suppressed;
    if (_settingsUnknown) return NotificationOutcome.failed;
    if (sync && !_mutesAreKnown()) return NotificationOutcome.failed;
    try {
      final conversation = await _directory.conversation(
        message.conversationId,
      );
      final kind = conversation.group || message.threadRootId != null
          ? NotificationKind.groupMessage
          : NotificationKind.message;
      final self = _directory.selfIdentityId;
      final sender = await _directory.contact(message.senderId);
      final target = NotificationTarget(
        kind, message.conversationId, threadRoot: message.threadRootId,
      );
      if (_skip(
        target,
        fromSelf:
            self != null &&
            message.senderId.toLowerCase() == self.toLowerCase(),
        senderIsBot: sender.isBot ?? false,
      )) {
        return suppressed;
      }
      if (_botRuleUndecided(target, sender.isBot)) {
        return NotificationOutcome.failed;
      }
      final locked = await _locked();
      final text = notificationText(
        l10n: _strings(),
        kind: kind,
        // Locked: "Jay" and the generic text, like a server push.
        title: locked ? null : conversation.title,
        previews: _previews && !locked,
        preview: _previewOf(message),
        senderName: sender.name,
        isThread: target.threadRoot != null,
      );
      await _show(target, text, quiet: sync);
      await _replaceServerPush(target, defer: sync);
      return NotificationOutcome.shown;
    } catch (_) {
      // A notification must never break message processing.
      return NotificationOutcome.failed;
    }
  }

  /// A reaction the inbox applied (spec 2026-11-07-message-reactions): only
  /// someone else's reaction on MY message notifies, under the same rules as
  /// a message (mute, open chat, previews). Removals never do, and neither
  /// do (spec 2026-11-11-bot-ack-reactions N3) a reaction that replaces the
  /// same person's earlier one on that message, nor any reaction of a bot:
  /// a bot's 👀 then ✅ acknowledges every message and would double the
  /// notifications of a bot chat.
  Future<NotificationOutcome> onReaction(AppliedReaction reaction) {
    final sync = replacingServerPush;
    return _tracked(
      reaction.conversationId,
      () => _onReaction(reaction, sync),
    );
  }

  Future<NotificationOutcome> _onReaction(
    AppliedReaction reaction,
    bool sync,
  ) async {
    const suppressed = NotificationOutcome.suppressed;
    final target = reaction.target;
    final self = _directory.selfIdentityId;
    if (reaction.emoji.isEmpty || reaction.replaced) return suppressed;
    if (target == null || self == null) return suppressed;
    if (target.senderId.toLowerCase() != self.toLowerCase()) return suppressed;
    // A reaction to my reply in a thread belongs to that thread (review 5
    // of 1.8.0): it obeys the thread's setting, collapses under the
    // thread's tag and opens the thread. Having written the reply, I take
    // part, so `default` and `all` notify and `none` never does. A thread
    // nobody could read the setting of stays quiet, like a thread message
    // without a decision: it must not show a name and a quoted text of a
    // thread the user silenced.
    final root = target.threadRootId;
    if (root != null &&
        (reaction.threadNotify ?? ThreadNotifyMode.none) ==
            ThreadNotifyMode.none) {
      return suppressed;
    }
    if (suppressMessages) return suppressed;
    if (_settingsUnknown) return NotificationOutcome.failed;
    if (sync && !_mutesAreKnown()) return NotificationOutcome.failed;
    try {
      final conversation = await _directory.conversation(
        reaction.conversationId,
      );
      final kind = conversation.group || root != null
          ? NotificationKind.groupMessage
          : NotificationKind.message;
      final sender = await _directory.contact(reaction.reactorId);
      if (sender.isBot == true) return suppressed;
      // With the thread root: the open-thread rule, the tag and the tap
      // target are then those of a message of that thread.
      final where = NotificationTarget(
        kind,
        reaction.conversationId,
        threadRoot: root,
      );
      if (_skip(
        where,
        fromSelf: reaction.reactorId.toLowerCase() == self.toLowerCase(),
        senderIsBot: false,
      )) {
        return suppressed;
      }
      // A bot's reaction never notifies, whatever the mute. In a push
      // sync an unknown reactor is therefore no proof either way (the
      // generic notification stays); the running app keeps showing it,
      // as before, unless the chat's mute depends on the answer.
      if (sender.isBot == null &&
          (sync || _botRuleUndecided(where, sender.isBot))) {
        return NotificationOutcome.failed;
      }
      final l10n = _strings();
      final locked = await _locked();
      final heading =
          locked ||
              conversation.title == null ||
              conversation.title!.trim().isEmpty
          ? 'Jay'
          : conversation.title!;
      final preview = _previewOf(target);
      final quoted = switch (preview?.kind) {
        PreviewKind.photo => l10n.notificationPhoto,
        PreviewKind.file => l10n.notificationFile,
        _ => truncatePreview(preview?.text ?? ''),
      };
      final body = _previews && !locked
          ? l10n.notificationReaction(
              sender.name ?? heading,
              reaction.emoji,
              quoted,
            )
          : root != null
          ? l10n.threadNotificationReply
          : genericNotificationBody(l10n, kind);
      await _show(where, NotificationText(heading, body), quiet: sync);
      await _replaceServerPush(where, defer: sync);
      return NotificationOutcome.shown;
    } catch (_) {
      // Best effort, like every notification.
      return NotificationOutcome.failed;
    }
  }

  /// A channel post that is new to this device.
  Future<void> onChannelPost(ChannelPostDto post) async {
    try {
      final target = NotificationTarget(
        NotificationKind.channelPost,
        post.channelId,
      );
      if (_skip(target, fromSelf: false)) return;
      final preview = switch (post.kind) {
        'image' => const MessagePreview.label(PreviewKind.photo),
        'poll' => const MessagePreview.label(PreviewKind.poll),
        _ => MessagePreview.text(post.body),
      };
      final text = notificationText(
        l10n: _strings(),
        kind: NotificationKind.channelPost,
        title: _directory.channelName(post.channelId),
        previews: _previews,
        preview: preview,
      );
      await _show(target, text);
    } catch (_) {}
  }

  /// A call started ringing on this device ([remoteDeviceId] is the caller).
  Future<void> onIncomingCall(String remoteDeviceId) async {
    final ring = ++_ringEpoch;
    try {
      final identity = await _directory.identityOfDevice(remoteDeviceId);
      final target = NotificationTarget(
        NotificationKind.incomingCall,
        identity,
      );
      if (ring != _ringEpoch || _skip(target, fromSelf: false)) return;
      final caller = await _directory.contact(identity);
      final text = notificationText(
        l10n: _strings(),
        kind: NotificationKind.incomingCall,
        title: caller.name,
        previews: _previews,
      );
      await _showRing(ring, target, text);
    } catch (_) {}
  }

  /// Shows the alert of ring number [ring], unless the ringing stopped or
  /// another ring replaced it meanwhile. WHY a number per ring: the names
  /// are looked up asynchronously, and a ring that was answered on another
  /// device during the lookup had nothing registered to cancel yet; the
  /// lookup then finished and showed an "incoming call" for a call that no
  /// longer rang, with nothing left to withdraw it.
  Future<void> _showRing(
    int ring,
    NotificationTarget target,
    NotificationText text,
  ) async {
    if (ring != _ringEpoch) return;
    _ringing = target;
    await _show(target, text);
    // Stopped while the notification was being handed to the system.
    if (ring != _ringEpoch && _ringing != target) {
      try {
        await _notifier.cancel(target);
      } catch (_) {}
    }
  }

  /// A group call rings on this device (group calls spec G10). Titled with
  /// the group's local name; the tap opens the group chat, whose banner
  /// offers Join.
  Future<void> onIncomingGroupCall(String groupId) async {
    final ring = ++_ringEpoch;
    try {
      final target = NotificationTarget(NotificationKind.incomingCall, groupId);
      if (_skip(target, fromSelf: false)) return;
      final group = await _directory.conversation(groupId);
      final text = notificationText(
        l10n: _strings(),
        kind: NotificationKind.incomingCall,
        title: group.title,
        previews: _previews,
      );
      await _showRing(ring, target, text);
    } catch (_) {}
  }

  /// The ringing stopped (answered, declined, missed): a stale "incoming
  /// call" must not stay in the tray.
  Future<void> onCallNotRinging() async {
    // Also a ring whose alert is still being prepared: see [_showRing].
    ++_ringEpoch;
    final ringing = _ringing;
    _ringing = null;
    if (ringing == null) return;
    try {
      await _notifier.cancel(ringing);
    } catch (_) {}
  }

  /// Another own device read [conversationId] completely (spec
  /// 2026-11-09-auto-resend-read-sync, S5): its notification goes, whether
  /// this device showed it or the OS showed a server push with the same tag
  /// (Android, web). Best effort, never throws.
  ///
  /// During a push sync ([replacingServerPush]) only this app's own
  /// notification goes at once; the generic one waits for
  /// [settleServerPushes] like after a message shown. WHY (review 4 of
  /// 1.8.0): a read state for an OLDER message is followed in the queue
  /// by a newer message of the same chat; cancelled here, the generic
  /// alert was gone before that message failed or missed the budget.
  Future<void> onConversationRead(String conversationId) async {
    if (!_supported) return;
    final sync = replacingServerPush;
    for (final kind in const [
      NotificationKind.message,
      NotificationKind.groupMessage,
    ]) {
      final target = NotificationTarget(kind, conversationId);
      try {
        await (sync ? _notifier.cancelLocal(target) : _notifier.cancel(target));
      } catch (_) {}
    }
    if (sync) {
      _deferredServerPush.putIfAbsent(
        conversationId.toLowerCase(),
        () => conversationId,
      );
    }
  }

  /// The message a notification of [conversationId] (or of its thread
  /// [threadRoot]) may still show was deleted for everyone: that
  /// notification goes, its text must not outlive the message (review 4
  /// of 1.8.0). Only what this app showed: a generic server push says
  /// nothing about the message and may stand for another one.
  Future<void> onPreviewDeleted(
    String conversationId, {
    String? threadRoot,
  }) async {
    if (!_supported) return;
    for (final kind in threadRoot != null
        ? const [NotificationKind.groupMessage]
        : const [NotificationKind.message, NotificationKind.groupMessage]) {
      try {
        await _notifier.cancelLocal(
          NotificationTarget(kind, conversationId, threadRoot: threadRoot),
        );
      } catch (_) {}
    }
  }

  /// A chat was deleted, here or on another own device: its notification
  /// goes like after a read, and so does the one of every thread in
  /// [threadRoots] (a thread notification has its own tag, which the
  /// conversation's cancel does not name; review 3 of 1.8.0).
  Future<void> onConversationDeleted(
    String conversationId,
    Iterable<String> threadRoots,
  ) async {
    await onConversationRead(conversationId);
    for (final root in threadRoots) {
      await onThreadRead(conversationId, root);
    }
  }

  /// A thread was read completely, here or on another own device.
  Future<void> onThreadRead(String conversationId, String root) async {
    if (!_supported) return;
    try {
      await _notifier.cancel(NotificationTarget(
        NotificationKind.groupMessage, conversationId, threadRoot: root,
      ));
    } catch (_) {
      // The notification may already have been dismissed by the system.
    }
  }

  /// A call that rang this device was not answered: the caller hung up
  /// (`cancelled`, call ringing spec R6) or the ringing timed out.
  /// [callerDeviceId] is null when the caller is unknown (a ring push carries
  /// no caller, R4). Unlike a ringing call this is shown even while the app
  /// is focused: nothing else tells the user about it.
  Future<void> onMissedCall(String? callerDeviceId) async {
    try {
      if (!_enabled || !_supported) return;
      if (_permission != NotifierPermission.granted) return;
      NotificationTarget? target;
      String? title;
      if (callerDeviceId != null) {
        final identity = await _directory.identityOfDevice(callerDeviceId);
        if (_muteOf(identity) == MuteMode.all) return;
        target = NotificationTarget(NotificationKind.incomingCall, identity);
        title = (await _directory.contact(identity)).name;
      }
      await _notifier.show(
        LocalNotification(
          target: target,
          title: title ?? 'Jay',
          body: _strings().notificationMissedCall,
        ),
      );
    } catch (_) {}
  }

  // -- Internals ----------------------------------------------------------------

  bool _skip(
    NotificationTarget target, {
    required bool fromSelf,
    bool senderIsBot = false,
  }) {
    if (!_supported || _permission != NotifierPermission.granted) return true;
    final path = _currentPath();
    final openRoot = path == null ? null : Uri.tryParse(path)?.queryParameters['thread'];
    final reason = notificationSkip(
      enabled: _enabled,
      kind: target.kind,
      conversationId: target.conversationId,
      fromSelf: fromSelf,
      appFocused: _appFocused(),
      openConversationId: target.threadRoot == openRoot ? openConversationOf(path) : null,
      mute: target.kind == NotificationKind.channelPost
          ? MuteMode.off
          : _muteOf(target.conversationId),
      senderIsBot: senderIsBot,
    );
    return reason != null;
  }

  /// Whether showing [target] depends on a bot flag nobody could tell:
  /// the chat is muted "bots only" and [senderIsBot] is unknown. Fail
  /// closed: nothing with sender and text is shown (outcome `failed`, so
  /// a push sync keeps the generic notification). Checked after [_skip],
  /// so every rule that does not need the flag has already decided.
  bool _botRuleUndecided(NotificationTarget target, bool? senderIsBot) =>
      senderIsBot == null &&
      target.kind != NotificationKind.channelPost &&
      _muteOf(target.conversationId) == MuteMode.bots;

  Future<void> _show(
    NotificationTarget target,
    NotificationText text, {
    bool quiet = false,
  }) => _notifier.show(
    LocalNotification(
      target: target,
      title: text.title,
      body: text.body,
      silent: quiet,
    ),
  );

  bool _mutesAreKnown() {
    try {
      return _mutesKnown?.call() ?? true;
    } on Object {
      return false;
    }
  }

  /// The local notification just shown says more than the generic one the
  /// OS posted for the server push of the same chat: that one goes, so the
  /// user does not see two for one message (Android; a no-op elsewhere).
  ///
  /// [defer]: during a push sync it only goes when the whole run proved
  /// complete ([settleServerPushes]).
  Future<void> _replaceServerPush(
    NotificationTarget target, {
    bool defer = false,
  }) async {
    if (defer) {
      final id = target.conversationId;
      _deferredServerPush.putIfAbsent(id.toLowerCase(), () => id);
      return;
    }
    try {
      await _notifier.cancelServerPush(target.conversationId);
    } catch (_) {
      // Best effort: at worst both stay.
    }
  }

  /// The end of a push sync. [withdraw] = the run was complete and every
  /// message since it began has a known outcome: the generic notification
  /// goes for each chat a local one was shown for and for each [pushed]
  /// chat (shown or proven to have nothing to show). Otherwise every
  /// generic notification stays, next to the local ones already shown:
  /// two for a chat is the price of never losing the alert for a message
  /// the run did not reach.
  Future<void> settleServerPushes({
    required bool withdraw,
    Iterable<String> pushed = const [],
  }) async {
    final ids = Map.of(_deferredServerPush);
    _deferredServerPush.clear();
    if (!withdraw) return;
    for (final id in pushed) {
      ids.putIfAbsent(id.toLowerCase(), () => id);
    }
    for (final id in ids.values) {
      await withdrawServerPush(id);
    }
  }

  /// Withdraws the OS-shown generic notification of [conversationId] when
  /// a sync proved there is nothing to show for it (spec
  /// 2026-12-19-background-sync: a muted chat, a control message).
  Future<void> withdrawServerPush(String conversationId) async {
    if (!_supported) return;
    try {
      await _notifier.cancelServerPush(conversationId);
    } catch (_) {}
  }

  static MessagePreview? _previewOf(Message message) {
    final body = message.body;
    if (body == null) return null;
    if (message.type == 'file') {
      try {
        final file = Attachment.decode(body);
        return MessagePreview.label(
          attachmentPreviewKind(file.name),
          caption: file.caption,
        );
      } catch (_) {
        return const MessagePreview.label(PreviewKind.file);
      }
    }
    if (message.type == 'media') {
      final info = MediaInfo.tryDecode(body);
      return switch (info?.kind) {
        null => const MessagePreview.label(PreviewKind.file),
        MediaKind.image => const MessagePreview.label(PreviewKind.photo),
        MediaKind.video => const MessagePreview.label(PreviewKind.video),
        MediaKind.voice => const MessagePreview.label(PreviewKind.voice),
        MediaKind.audio => const MessagePreview.label(PreviewKind.audio),
        MediaKind.file => MessagePreview.fileName(info!.name),
      };
    }
    if (message.type == pollMessageType) {
      final poll = PollPayload.tryDecode(body);
      if (poll != null) return MessagePreview.text('📊 ${poll.question}');
    }
    // Spec 2026-12-08-bot-forms: a form is announced as "Form", never with
    // its title or fields (the body is JSON and may name private data).
    if (message.type == formMessageType ||
        message.type == formSummaryMessageType) {
      return const MessagePreview.label(PreviewKind.form);
    }
    return MessagePreview.text(body);
  }

  Future<void> _request() async {
    try {
      _permission = await _notifier.requestPermission();
    } catch (_) {
      _permission = NotifierPermission.denied;
    }
    _asked = true;
    await _prefs.write(_keyAsked, 'true');
    _changed();
  }

  Future<void> _registerPush() async {
    if (!_enabled || _permission != NotifierPermission.granted) return;
    final push = _ensurePush();
    if (push == null) return;
    final registration = _registering ??= push.register().then<void>((_) {});
    try {
      await registration;
    } finally {
      if (identical(_registering, registration)) _registering = null;
      _changed();
    }
  }

  PushService? _ensurePush() {
    final provider = _pushProvider;
    final api = _api;
    final deviceId = _deviceId();
    if (provider == null ||
        api == null ||
        deviceId == null ||
        deviceId.isEmpty) {
      return null;
    }
    return _push ??= PushService(
      api,
      deviceId,
      provider: provider,
      locale: _locale,
      onOpened: openFromData,
      onTransportChanged: _changed,
      onForegroundPush: _onForegroundPush,
      ringCalls: _ringCalls,
      voip: _voip,
      sealing: _pushSealing,
    );
  }

  /// [unreadable] is the answer when the store throws; a privacy setting
  /// passes its restrictive value there.
  Future<bool> _readBool(String key, bool fallback, {bool? unreadable}) async {
    try {
      final value = await _prefs.read(key);
      return value == null ? fallback : value == 'true';
    } catch (_) {
      return unreadable ?? fallback;
    }
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final s in _subscriptions) {
      s.cancel();
    }
    _push?.dispose();
    super.dispose();
  }
}

/// The conversation (or channel) whose screen is [path], null for any other
/// screen. Only the chat itself counts: its bot-talk settings page does not.
String? openConversationOf(String? path) {
  if (path == null) return null;
  final segments = Uri.parse(path).pathSegments;
  if (segments.length == 2 && segments[0] == 'chats') return segments[1];
  if (segments.length == 4 &&
      segments[0] == 'spaces' &&
      segments[2] == 'channels') {
    return segments[3];
  }
  if (segments.length == 3 &&
      segments[0] == 'channels' &&
      segments[1] == 'feed') {
    return segments[2];
  }
  return null;
}

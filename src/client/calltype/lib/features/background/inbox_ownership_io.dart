// ---------------------------------------------------------------------------
// inbox_ownership_io.dart - who may run the inbox: the UI or the background
// ---------------------------------------------------------------------------
// Spec 2026-12-19-background-sync, section "Single writer".
//
// WHY: `MessageProcessingQueue` serializes decrypts and sends, but it is an
// object of ONE isolate. On Android a message push is handled in a second
// isolate (firebase_messaging's background engine) that has its own database
// connection and its own queue. Two isolates stepping the same Double
// Ratchet session lose an update and break the session.
//
// Rule: the UI isolate owns the inbox whenever it lives. The background
// isolate hands the push to it and only waits. Only when no UI isolate
// answers does the background isolate work itself, and a UI that starts
// meanwhile asks it to stop and waits before it opens the database.
//
// The two find each other through named ports (`IsolateNameServer`), which
// live as long as the process. Every wait is bounded, so a broken peer can
// delay but never hang the app or the push handler.
// ---------------------------------------------------------------------------

import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

/// Seam over [IsolateNameServer] so the protocol is testable without Flutter.
abstract class PortRegistry {
  SendPort? lookup(String name);
  bool register(SendPort port, String name);
  bool remove(String name);
}

class IsolatePortRegistry implements PortRegistry {
  const IsolatePortRegistry();

  @override
  SendPort? lookup(String name) => IsolateNameServer.lookupPortByName(name);

  @override
  bool register(SendPort port, String name) =>
      IsolateNameServer.registerPortWithName(port, name);

  @override
  bool remove(String name) => IsolateNameServer.removePortNameMapping(name);
}

const uiInboxPort = 'jay.inbox.ui';
const backgroundInboxPort = 'jay.inbox.bg';

const _sync = 'sync';
const _accepted = 'accepted';
const _done = 'done';
const _yield = 'yield';
const _released = 'released';

/// The UI isolate's side. [claim] before the database is opened.
class UiInboxOwner {
  UiInboxOwner({
    PortRegistry registry = const IsolatePortRegistry(),
    this.handoffTimeout = const Duration(seconds: 15),
  }) : _registry = registry;

  final PortRegistry _registry;

  /// Longest wait for a background run to stop: its budget plus a margin
  /// (the run has ONE deadline from the push on, so a living run is over
  /// by then). After it the registration is removed; a run that is alive
  /// after all sees that at its next message and stops
  /// ([BackgroundInboxOwner.yieldRequested]).
  final Duration handoffTimeout;

  ReceivePort? _port;

  /// Runs the sync for a push the background isolate received. Set once
  /// the app's services exist; until then a request is answered as done
  /// (the starting app connects its hub and fetches everything anyway).
  Future<void> Function(Map<String, String> data)? onSync;

  /// Registers this isolate as the owner and, when a background run holds
  /// the inbox, asks it to stop and waits for its release.
  Future<void> claim() async {
    if (_port != null) return;
    final port = _port = ReceivePort();
    port.listen(_onMessage);
    // A previous UI isolate of this process (activity destroyed) leaves a
    // dead port behind; the newest UI isolate is the owner.
    _registry.remove(uiInboxPort);
    _registry.register(port.sendPort, uiInboxPort);
    // Register first, look up second: the background side does the same
    // in the other order, so whichever comes later sees the other.
    final background = _registry.lookup(backgroundInboxPort);
    if (background == null) return;
    final reply = ReceivePort();
    try {
      background.send([_yield, reply.sendPort]);
      await reply.first.timeout(handoffTimeout);
    } on TimeoutException {
      _registry.remove(backgroundInboxPort);
    } finally {
      reply.close();
    }
  }

  Future<void> _onMessage(Object? message) async {
    if (message is! List || message.length < 2) return;
    final reply = message[1];
    if (message[0] != _sync || reply is! SendPort) return;
    // At once, before any work: this answer is how the background isolate
    // tells a living UI from a dead port.
    reply.send(_accepted);
    try {
      final raw = message.length > 2 ? message[2] : null;
      final data = <String, String>{
        if (raw is Map)
          for (final e in raw.entries)
            if (e.key is String && e.value is String)
              e.key as String: e.value as String,
      };
      await onSync?.call(data);
    } on Object {
      // The push handler only waits; the generic notification stays.
    } finally {
      reply.send(_done);
    }
  }

  void dispose() {
    final port = _port;
    if (port == null) return;
    if (_registry.lookup(uiInboxPort) == port.sendPort) {
      _registry.remove(uiInboxPort);
    }
    port.close();
    _port = null;
  }
}

/// The background isolate's side, one per push.
class BackgroundInboxOwner {
  BackgroundInboxOwner({
    PortRegistry registry = const IsolatePortRegistry(),
    this.answerTimeout = const Duration(seconds: 2),
  }) : _registry = registry;

  final PortRegistry _registry;

  /// How long a living UI isolate may take to answer. It answers from its
  /// port handler before doing any work, so only a dead port (the engine
  /// was destroyed, the process lives) or a blocked isolate runs into it.
  final Duration answerTimeout;

  ReceivePort? _port;
  final _waiting = <SendPort>[];
  bool _yieldRequested = false;

  /// Stop after the message in hand, then [release]: a starting UI isolate
  /// asked for the inbox, or it gave up waiting and removed this run's
  /// registration (or another run replaced it). WHY the second part: the
  /// UI's wait is bounded, so its timeout is no proof that this run died;
  /// a run that was only slow must not keep writing next to the app.
  bool get yieldRequested => _yieldRequested || _evicted;

  bool get _evicted {
    final port = _port;
    return port != null &&
        _registry.lookup(backgroundInboxPort) != port.sendPort;
  }

  /// True when a UI isolate took the push and finished (or [wait] ran
  /// out); the caller does nothing more. False when this isolate now owns
  /// the inbox: do the work, then [release] in a `finally`.
  Future<bool> delegate(
    Map<String, String> data, {
    required Duration wait,
  }) async {
    final first = _registry.lookup(uiInboxPort);
    if (first != null && await _handOver(first, data, wait)) return true;
    final port = _port = ReceivePort();
    port.listen(_onMessage);
    _registry.remove(backgroundInboxPort);
    _registry.register(port.sendPort, backgroundInboxPort);
    // Look again AFTER registering: a UI isolate that started in between
    // either sees this registration (and asks to yield) or is seen here.
    final second = _registry.lookup(uiInboxPort);
    if (second != null &&
        second != first &&
        await _handOver(second, data, wait)) {
      release();
      return true;
    }
    return false;
  }

  Future<bool> _handOver(
    SendPort ui,
    Map<String, String> data,
    Duration wait,
  ) async {
    final reply = ReceivePort();
    final answers = StreamIterator<Object?>(reply);
    try {
      ui.send([_sync, reply.sendPort, data]);
      if (!await answers.moveNext().timeout(answerTimeout) ||
          answers.current != _accepted) {
        return false;
      }
      try {
        // Only keeps the handler (and its wake lock) alive while the UI
        // isolate works; the result is the UI's business.
        await answers.moveNext().timeout(wait);
      } on TimeoutException {
        // Still the UI's inbox: never take over a UI that answered.
      }
      return true;
    } on TimeoutException {
      return false;
    } finally {
      await answers.cancel();
      reply.close();
    }
  }

  void _onMessage(Object? message) {
    if (message is! List || message.length < 2) return;
    final reply = message[1];
    if (message[0] != _yield || reply is! SendPort) return;
    _yieldRequested = true;
    _waiting.add(reply);
  }

  /// Gives the inbox up: call after the database was closed.
  void release() {
    final port = _port;
    if (port == null) return;
    if (_registry.lookup(backgroundInboxPort) == port.sendPort) {
      _registry.remove(backgroundInboxPort);
    }
    for (final waiting in _waiting) {
      waiting.send(_released);
    }
    _waiting.clear();
    port.close();
    _port = null;
  }
}

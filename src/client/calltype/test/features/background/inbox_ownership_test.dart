// Single writer across isolates (spec 2026-12-19-background-sync): the
// port protocol between the app's isolate and the background push handler.
// Real ports, a fake name server; every real-time limit is at least 500 ms.
import 'dart:async';
import 'dart:isolate';

import 'package:calltype/features/background/inbox_ownership_io.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeRegistry implements PortRegistry {
  final ports = <String, SendPort>{};

  @override
  SendPort? lookup(String name) => ports[name];

  @override
  bool register(SendPort port, String name) {
    if (ports.containsKey(name)) return false;
    ports[name] = port;
    return true;
  }

  @override
  bool remove(String name) => ports.remove(name) != null;
}

const _short = Duration(milliseconds: 500);
const _long = Duration(seconds: 30);

void main() {
  late FakeRegistry registry;
  setUp(() => registry = FakeRegistry());

  test('a living UI isolate takes the push and runs the sync itself; the '
      'background never owns the inbox', () async {
    final ui = UiInboxOwner(registry: registry);
    addTearDown(ui.dispose);
    await ui.claim();
    final synced = <Map<String, String>>[];
    final finish = Completer<void>();
    ui.onSync = (data) async {
      synced.add(data);
      await finish.future;
    };
    final background = BackgroundInboxOwner(
      registry: registry,
      answerTimeout: _long,
    );

    var done = false;
    final delegated = background
        .delegate({'type': 'message', 'conversationId': 'c1'}, wait: _long)
        .whenComplete(() => done = true);
    await pumpEventQueue();
    expect(synced, [
      {'type': 'message', 'conversationId': 'c1'},
    ]);
    expect(done, isFalse, reason: 'the handler waits while the UI works');
    expect(registry.lookup(backgroundInboxPort), isNull);

    finish.complete();
    expect(await delegated, isTrue);
    expect(registry.lookup(backgroundInboxPort), isNull);
  });

  test('a UI isolate that has no services yet still answers (its start '
      'fetches everything)', () async {
    final ui = UiInboxOwner(registry: registry);
    addTearDown(ui.dispose);
    await ui.claim();
    final background = BackgroundInboxOwner(
      registry: registry,
      answerTimeout: _long,
    );
    expect(await background.delegate({}, wait: _long), isTrue);
  });

  test('no UI isolate: the background owns the inbox until release', () async {
    final background = BackgroundInboxOwner(
      registry: registry,
      answerTimeout: _long,
    );
    expect(await background.delegate({}, wait: _long), isFalse);
    expect(registry.lookup(backgroundInboxPort), isNotNull);
    expect(background.yieldRequested, isFalse);
    background.release();
    expect(registry.lookup(backgroundInboxPort), isNull);
  });

  test('a dead UI port (engine destroyed, process alive) does not answer: '
      'the background takes over after the answer timeout', () async {
    final dead = ReceivePort();
    registry.register(dead.sendPort, uiInboxPort);
    dead.close();
    final background = BackgroundInboxOwner(
      registry: registry,
      answerTimeout: _short,
    );
    addTearDown(background.release);

    expect(await background.delegate({}, wait: _long), isFalse);
    expect(registry.lookup(backgroundInboxPort), isNotNull);
  });

  test('a UI isolate that accepted is never taken over, however long it '
      'works', () async {
    final ui = UiInboxOwner(registry: registry);
    addTearDown(ui.dispose);
    await ui.claim();
    final never = Completer<void>();
    ui.onSync = (_) => never.future;
    final background = BackgroundInboxOwner(
      registry: registry,
      answerTimeout: _long,
    );

    expect(await background.delegate({}, wait: _short), isTrue);
    expect(registry.lookup(backgroundInboxPort), isNull);
    never.complete();
  });

  test('an app that starts during a background run makes it yield and '
      'waits for the release before it goes on', () async {
    final background = BackgroundInboxOwner(
      registry: registry,
      answerTimeout: _long,
    );
    expect(await background.delegate({}, wait: _long), isFalse);

    final ui = UiInboxOwner(registry: registry, handoffTimeout: _long);
    addTearDown(ui.dispose);
    var claimed = false;
    final claim = ui.claim().whenComplete(() => claimed = true);
    await pumpEventQueue();
    expect(background.yieldRequested, isTrue);
    expect(claimed, isFalse, reason: 'the database is still the run\'s');

    background.release();
    await claim;
    expect(claimed, isTrue);
    expect(registry.lookup(backgroundInboxPort), isNull);
    expect(registry.lookup(uiInboxPort), isNotNull);

    // From now on a push is handed to the app.
    final next = BackgroundInboxOwner(registry: registry, answerTimeout: _long);
    expect(await next.delegate({}, wait: _long), isTrue);
  });

  test('an app that gave up waiting for a run that is only slow: the run '
      'sees it at its next message and stops', () async {
    final background = BackgroundInboxOwner(
      registry: registry,
      answerTimeout: _long,
    );
    expect(await background.delegate({}, wait: _long), isFalse);
    expect(background.yieldRequested, isFalse);
    // The run's isolate is busy: the yield request waits in its port
    // while the app's bounded wait runs out.
    final ui = UiInboxOwner(registry: registry, handoffTimeout: _short);
    addTearDown(ui.dispose);
    final watch = Stopwatch()..start();
    final claim = ui.claim();
    while (watch.elapsed < _short + const Duration(milliseconds: 100)) {
      // Busy on purpose: no event (the yield request) is delivered.
    }
    await claim;

    // However the app's request fared, the removed registration tells.
    expect(registry.lookup(backgroundInboxPort), isNull);
    expect(background.yieldRequested, isTrue);
    background.release();
    expect(registry.lookup(uiInboxPort), isNotNull);
  });

  test('a later run that replaced this one\'s registration stops it', () async {
    final first = BackgroundInboxOwner(
      registry: registry,
      answerTimeout: _long,
    );
    expect(await first.delegate({}, wait: _long), isFalse);
    final second = BackgroundInboxOwner(
      registry: registry,
      answerTimeout: _long,
    );
    expect(await second.delegate({}, wait: _long), isFalse);

    expect(first.yieldRequested, isTrue);
    expect(second.yieldRequested, isFalse);
    first.release();
    expect(registry.lookup(backgroundInboxPort), isNotNull, reason: 'second');
    second.release();
  });

  test('a stale background registration cannot hang the app start', () async {
    final dead = ReceivePort();
    registry.register(dead.sendPort, backgroundInboxPort);
    dead.close();
    final ui = UiInboxOwner(registry: registry, handoffTimeout: _short);
    addTearDown(ui.dispose);

    await ui.claim();

    expect(registry.lookup(backgroundInboxPort), isNull);
    expect(registry.lookup(uiInboxPort), isNotNull);
  });

  test('a new UI isolate replaces a dead one\'s registration', () async {
    final dead = ReceivePort();
    registry.register(dead.sendPort, uiInboxPort);
    dead.close();
    final ui = UiInboxOwner(registry: registry);
    addTearDown(ui.dispose);
    await ui.claim();
    expect(registry.lookup(uiInboxPort), isNot(dead.sendPort));
  });

  test('an app that starts while the background is still asking a dead '
      'port is seen before the background works', () async {
    final dead = ReceivePort();
    registry.register(dead.sendPort, uiInboxPort);
    dead.close();
    final background = BackgroundInboxOwner(
      registry: registry,
      answerTimeout: _short,
    );
    final delegating = background.delegate({}, wait: _long);
    // The app starts while the background waits for the dead port.
    final ui = UiInboxOwner(registry: registry);
    addTearDown(ui.dispose);
    await ui.claim();
    var synced = 0;
    ui.onSync = (_) async => synced++;

    expect(await delegating, isTrue);
    expect(synced, 1);
    expect(registry.lookup(backgroundInboxPort), isNull);
  });
}

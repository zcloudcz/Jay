import 'package:calltype/features/canvas/canvas_controller.dart';
import 'package:calltype/features/canvas/canvas_markdown.dart';
import 'package:calltype/features/canvas/canvas_screen.dart';
import 'package:calltype/l10n/l10n.dart';
import 'package:calltype_core/spaces/canvas_reader.dart';
import 'package:calltype_core/spaces/canvas_service.dart';
import 'package:calltype_core/spaces/space_api.dart' show SpaceSettings;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';

class _Canvas extends ChangeNotifier implements CanvasController {
  _Canvas({this.scopeId = 'space'});

  @override
  String get spaceId => 'space';
  @override
  final String scopeId;
  @override
  CanvasReadStatus? lastRead;
  @override
  CanvasSaveResult? lastResult;
  @override
  List<CanvasVersionEntry> versions = const [];
  @override
  CanvasView? view;

  var attempts = 0;
  String? saved;
  String? summary;

  void show({
    CanvasState state = CanvasState.synced,
    bool canEdit = true,
    bool pending = false,
    String? draft,
    String text = '# Release\nCurrent notes',
    CanvasConflict? conflict,
  }) {
    view = CanvasView(
      scopeId: scopeId,
      spaceId: spaceId,
      state: state,
      text: text,
      version: 3,
      editor: 'Jana',
      editedAt: DateTime.utc(2026, 12, 9).millisecondsSinceEpoch,
      canEdit: canEdit,
      rekeyPending: pending,
      encodedBytes: 143,
      draft: draft,
      conflict: conflict,
    );
    notifyListeners();
  }

  @override
  Future<void> open() async {}

  @override
  Future<void> refresh() async => show();

  @override
  Future<void> saveDraft(String text) async =>
      show(state: CanvasState.editing, draft: text);

  @override
  Future<void> discardDraft() async => show();

  @override
  Future<CanvasSaveResult> publish({String? summary}) async {
    attempts++;
    saved = view?.draft;
    this.summary = summary;
    show();
    return lastResult = CanvasSaveResult.mergedAndSaved;
  }

  @override
  Future<CanvasSaveResult> resolveConflict(
    String text, {
    String? summary,
  }) async {
    await saveDraft(text);
    return publish(summary: summary);
  }

  @override
  Future<CanvasSaveResult> clear({String? summary}) =>
      throw UnimplementedError();

  @override
  Future<CanvasSaveResult> restore(int version, {String? summary}) =>
      throw UnimplementedError();
}

Future<void> tapText(WidgetTester tester, String label) async {
  await tester.pumpAndSettle();
  final target = find.text(label).last;
  final scroll = find.ancestor(of: target, matching: find.byType(ListView));
  if (scroll.evaluate().isNotEmpty) {
    await Scrollable.ensureVisible(tester.element(target), alignment: 0.6);
    await tester.pumpAndSettle();
  }
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('saves from an anchored draft and reports a clean merge', (
    tester,
  ) async {
    final canvas = _Canvas()..show();
    addTearDown(canvas.dispose);
    await tester.pumpWidget(
      localizedApp(
        home: CanvasScreen(
          space: canvas,
          spaceName: 'Studio',
          identityId: '00000000-0000-4000-8000-000000000001',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Current notes'), findsOneWidget);
    await tapText(tester, l10nEn.chatMessageEdit);
    expect(find.text(l10nEn.canvasDraft), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('canvas-editor')),
      'My edits',
    );
    await tester.enterText(
      find.widgetWithText(TextField, l10nEn.canvasPublishNote),
      'Reason',
    );
    await tapText(tester, l10nEn.commonSave);
    expect(canvas.saved, 'My edits');
    expect(canvas.summary, 'Reason');
    expect(find.text(l10nEn.canvasMerged), findsOneWidget);
  });

  testWidgets(
    'a conflict exposes both texts and only saves after reconciliation',
    (tester) async {
      final canvas = _Canvas()
        ..show(
          state: CanvasState.conflict,
          draft: 'My draft',
          conflict: const CanvasConflict(
            ours: 'My draft',
            theirs: 'Remote edit',
            theirsVersion: 3,
          ),
        );
      addTearDown(canvas.dispose);
      await tester.pumpWidget(
        localizedApp(
          home: CanvasScreen(
            space: canvas,
            spaceName: 'Studio',
            identityId: '00000000-0000-4000-8000-000000000001',
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(l10nEn.canvasConflict), findsOneWidget);
      expect(find.text('Remote edit'), findsOneWidget);
      expect(find.text('My draft'), findsOneWidget);
      expect(canvas.attempts, 0);
      await tapText(tester, l10nEn.chatMessageEdit);
      await tester.enterText(
        find.byKey(const ValueKey('canvas-editor')),
        'Combined',
      );
      expect(canvas.attempts, 0);
      await tapText(tester, l10nEn.canvasResolve);
      expect(canvas.saved, 'Combined');
      expect(canvas.attempts, 1);
    },
  );

  testWidgets('locked, read-only, oversized and pending rotation states', (
    tester,
  ) async {
    final canvas = _Canvas()..show(state: CanvasState.locked, canEdit: false);
    addTearDown(canvas.dispose);
    await tester.pumpWidget(
      localizedApp(
        home: CanvasScreen(
          space: canvas,
          spaceName: 'Studio',
          identityId: '00000000-0000-4000-8000-000000000001',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(l10nEn.canvasReadOnly), findsOneWidget);
    expect(find.text(l10nEn.canvasSync), findsOneWidget);
    expect(find.text(l10nEn.chatMessageEdit), findsNothing);
    await tester.tap(find.byTooltip(l10nEn.commonRetry));
    await tester.pumpAndSettle();
    await tapText(tester, l10nEn.chatMessageEdit);
    final field = find.byKey(const ValueKey('canvas-editor'));
    await tester.enterText(
      find.widgetWithText(TextField, l10nEn.canvasPublishNote),
      'é' * 121,
    );
    await tester.pump();
    expect(find.text(l10nEn.canvasTooLong), findsOneWidget);
    FilledButton save() =>
        tester.widget(find.widgetWithText(FilledButton, l10nEn.commonSave));
    expect(save().onPressed, isNull);
    await tester.enterText(
      find.widgetWithText(TextField, l10nEn.canvasPublishNote),
      '',
    );
    await tester.enterText(field, 'Text within the limits');
    canvas.show(state: CanvasState.editing, pending: true);
    await tester.pump();
    expect(find.text(l10nEn.canvasRotation), findsOneWidget);
    expect(save().onPressed, isNull);
    expect(canvas.attempts, 0);
  });

  testWidgets('who may edit under canvasEdit=admins: the channel canvas '
      'names its managers too, the space canvas does not (AC-F4)', (
    tester,
  ) async {
    final space = _Canvas()..show(text: 'Space notes');
    final channel = _Canvas(scopeId: 'board')..show(text: 'Board notes');
    addTearDown(space.dispose);
    addTearDown(channel.dispose);
    await tester.pumpWidget(
      localizedApp(
        home: CanvasScreen(
          space: space,
          spaceName: 'Studio',
          channel: channel,
          channelName: 'board',
          identityId: '00000000-0000-4000-8000-000000000001',
          editPolicy: (_) => const SpaceSettings(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Board notes'), findsOneWidget);
    expect(find.text(l10nEn.canvasChannelAdminsEdit), findsOneWidget);
    expect(find.text(l10nEn.canvasAdminsEdit), findsNothing);
    await tapText(tester, l10nEn.canvasSpace);
    expect(find.text(l10nEn.canvasAdminsEdit), findsOneWidget);
    expect(find.text(l10nEn.canvasChannelAdminsEdit), findsNothing);
  });

  testWidgets(
    'canvas tabs isolate notes and live access loss hides the draft',
    (tester) async {
      final space = _Canvas()..show(text: 'Space-only text');
      final channel = _Canvas(scopeId: 'private')..show(text: 'Private notes');
      final access = ValueNotifier(true);
      addTearDown(space.dispose);
      addTearDown(channel.dispose);
      addTearDown(access.dispose);
      await tester.pumpWidget(
        localizedApp(
          home: CanvasScreen(
            space: space,
            spaceName: 'Studio',
            channel: channel,
            channelName: 'Private',
            identityId: '00000000-0000-4000-8000-000000000001',
            membershipChanges: access,
            canReadScope: (scope) => scope == 'space' || access.value,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Private notes'), findsOneWidget);
      expect(find.text('Space-only text'), findsNothing);
      await tapText(tester, l10nEn.canvasSpace);
      expect(find.text('Space-only text'), findsOneWidget);
      expect(find.text('Private notes'), findsNothing);
      await tapText(tester, l10nEn.canvasChannel);
      await tapText(tester, l10nEn.chatMessageEdit);
      access.value = false;
      await tester.pumpAndSettle();
      expect(find.text(l10nEn.spaceUnavailable), findsOneWidget);
      expect(find.byKey(const ValueKey('canvas-editor')), findsNothing);
      expect(find.text('Private notes'), findsNothing);
    },
  );

  testWidgets(
    'Markdown uses text and explicit links, never image widgets or HTML',
    (tester) async {
      await tester.pumpWidget(
        localizedApp(
          home: const Scaffold(
            body: CanvasMarkdown(
              '# Goals\n**Ship**\n![Image](https://example.test/x)\n<img src="https://example.test/y">\n[Docs](https://example.test)',
            ),
          ),
        ),
      );
      expect(find.text('Goals', findRichText: true), findsOneWidget);
      expect(find.text('Ship', findRichText: true), findsOneWidget);
      expect(find.byType(Image), findsNothing);
      expect(find.byType(TextButton), findsOneWidget);
      expect(find.widgetWithText(TextButton, 'Docs'), findsOneWidget);
    },
  );

  for (final locale in [
    const Locale('cs'),
    const Locale('ar'),
    const Locale('de'),
  ]) {
    testWidgets('canvas is readable at 200% in ${locale.languageCode}', (
      tester,
    ) async {
      final canvas = _Canvas()..show();
      addTearDown(canvas.dispose);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        localizedApp(
          locale: locale,
          home: CanvasScreen(
            space: canvas,
            spaceName: 'Studio',
            identityId: '00000000-0000-4000-8000-000000000001',
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l = lookupAppLocalizations(locale);
      expect(find.text('${l.canvasTitle} / Studio'), findsOneWidget);
      expect(
        Directionality.of(tester.element(find.byType(CanvasMarkdown))),
        locale.languageCode == 'ar' ? TextDirection.rtl : TextDirection.ltr,
      );
      expect(tester.takeException(), isNull);
    });
  }
}

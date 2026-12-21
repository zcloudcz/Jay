import 'dart:async';
import 'dart:convert';

import 'package:archive/archive.dart' show GZipDecoder;
import 'package:calltype/core/app_version.dart';
import 'package:calltype/core/diag/diag.dart';
import 'package:calltype/features/bug_report/bug_report.dart';
import 'package:calltype/features/bug_report/bug_report_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';

void main() {
  final l = l10nEn;
  for (final outcome in BugReportResult.values) {
    testWidgets('report preview and explicit delivery: ${outcome.name}', (
      tester,
    ) async {
      final gate = Completer<void>();
      final shared = <BugReport>[];
      final sent = <List<int>>[];
      final events = ['{"event":"ring"}'];
      final time = DateTime(2026, 12, 21, 14, 30);
      final service = BugReportService(
        snapshot: () async => DiagSnapshot([...events], from: time, to: time),
        findByHandle: (handle) async =>
            outcome == BugReportResult.supportUnavailable
            ? {}
            : {'isBot': true, 'deviceId': 'bot', 'userHandle': handle},
        selfDeviceId: 'me',
        platform: 'android',
        osVersion: '14',
        deviceModel: outcome == BugReportResult.queued ? 'Pixel 8' : '',
        openConversation: (_, _) async {},
        sendFile: (_, _, bytes) async {
          sent.add(bytes);
          if (outcome == BugReportResult.failed) throw StateError('offline');
          if (outcome == BugReportResult.queued) await gate.future;
        },
      );
      if (outcome == BugReportResult.tooSoon) {
        await service.send(await service.prepare(''));
      }
      await tester.pumpWidget(
        localizedApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => IconButton(
                icon: const Icon(Icons.bug_report),
                onPressed: () => Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => BugReportScreen(
                      service: service,
                      share: (report) async {
                        shared.add(report);
                        return true;
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.bug_report));
      await tester.pumpAndSettle();
      expect(find.textContaining('1 · 0.02 KB'), findsOneWidget);
      expect(find.textContaining('2:30:00'), findsOneWidget);
      expect(find.text(l.settingsVersion(appVersion)), findsOneWidget);
      final system = outcome == BugReportResult.queued
          ? 'android 14, Pixel 8'
          : 'android 14';
      expect(find.text(system), findsOneWidget);
      expect(find.textContaining(supportHandle), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'missed call');
      Future<void> tap(String label) async {
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(label));
        await tester.pumpAndSettle();
        await tester.tap(find.text(label));
        await tester.pump();
      }

      await tap(l.bugReportShow);
      await tester.pumpAndSettle();
      final preview = tester
          .widget<SelectableText>(find.byType(SelectableText))
          .data!;
      expect(preview, contains('"text": "missed call"'));
      events.add('{"event":"connected"}');
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(shared, isEmpty);
      if (outcome == BugReportResult.queued) {
        await tap(l.bugReportShare);
        await tester.pumpAndSettle();
        expect(jsonDecode(shared.single.json), jsonDecode(preview));
        events.add('{"event":"ended"}');
      }
      await tap(l.bugReportSend);
      if (outcome == BugReportResult.queued) {
        await tester.pump();
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        gate.complete();
      }
      await tester.pumpAndSettle();
      if (outcome == BugReportResult.queued) {
        expect(sent.single, orderedEquals(shared.single.bytes));
        final delivered = utf8.decode(GZipDecoder().decodeBytes(sent.single));
        expect(jsonDecode(delivered), jsonDecode(preview));
      } else {
        expect(shared, isEmpty);
      }
      expect(
        find.text(switch (outcome) {
          BugReportResult.queued => l.bugReportSent,
          BugReportResult.tooSoon => l.bugReportTooSoon,
          BugReportResult.supportUnavailable => l.bugReportUnavailable,
          BugReportResult.failed => l.bugReportFailed,
        }),
        findsOneWidget,
      );
      if (outcome == BugReportResult.queued) {
        expect(find.byType(BugReportScreen), findsNothing);
      } else {
        await tester.enterText(find.byType(TextField), 'updated');
        await tap(l.bugReportShare);
        await tester.pumpAndSettle();
        expect(shared.single.note, 'updated');
        // The log is the one the screen shows ("1 ·" above), not a new
        // one taken because the note changed (review 3 of 1.9.0).
        expect(shared.single.events, 1);
      }
    });
  }
}

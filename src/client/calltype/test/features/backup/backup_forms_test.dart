import 'dart:convert';

import 'package:calltype/features/backup/backup_controller.dart';
import 'package:calltype/features/backup/backup_import.dart';
import 'package:calltype/features/forms/form_summary.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// Bot forms in the backup and in history transfer (both use
/// buildBackupData; spec 2026-12-08-bot-forms section 4): a request goes out
/// as text + `form`, an answer row as text + `formSummary`, and no value of a
/// sensitive form is anywhere in the JSON.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  const secret = 'sk-TOP-SECRET-VALUE';

  final secretForm = FormRequest(
    id: 'key',
    title: 'OpenAI key',
    fields: const [
      BotFormField(id: 'k', label: 'Key', type: FormFieldType.secret),
    ],
    expiresAt: DateTime.utc(2030),
  );
  final survey = FormRequest(
    id: 'survey',
    title: 'Lunch',
    fields: const [
      BotFormField(
        id: 'pick',
        label: 'Pick',
        type: FormFieldType.choice,
        options: ['pizza', 'sushi'],
      ),
    ],
    expiresAt: DateTime.utc(2030),
  );

  late AppDatabase source;
  late AppDatabase target;
  setUp(() async {
    source = AppDatabase.forTesting(NativeDatabase.memory());
    target = AppDatabase.forTesting(NativeDatabase.memory());
    await source
        .into(source.conversations)
        .insert(ConversationsCompanion.insert(id: 'bot', type: 'direct'));
    Future<void> row(String id, String type, String body, String sender) =>
        source
            .into(source.messages)
            .insert(
              MessagesCompanion.insert(
                id: id,
                conversationId: 'bot',
                senderId: sender,
                body: Value(body),
                type: Value(type),
                status: const Value('sent'),
                createdAt: DateTime.utc(2026),
              ),
            );
    await row('r1', formMessageType, secretForm.encode(), 'bot');
    await row('r2', formMessageType, survey.encode(), 'bot');
    await row(
      formSummaryId('r1'),
      formSummaryMessageType,
      FormSummary(
        formId: 'key',
        requestId: 'r1',
        title: 'OpenAI key',
        state: BotFormState.submitted,
        sensitive: true,
        answeredAt: 1,
        // A buggy caller handing values in: the codec must still drop them.
        answers: const {'k': secret},
      ).encode(),
      'me',
    );
    await row(
      formSummaryId('r2'),
      formSummaryMessageType,
      FormSummary(
        formId: 'survey',
        requestId: 'r2',
        title: 'Lunch',
        state: BotFormState.submitted,
        sensitive: false,
        answeredAt: 2,
        answers: const {'pick': 'sushi'},
      ).encode(),
      'me',
    );
  });

  tearDown(() async {
    await source.close();
    await target.close();
  });

  test('no value of a sensitive form is in the exported JSON', () async {
    final data = await buildBackupData(source);
    final text = jsonEncode(data);
    expect(text, isNot(contains(secret)));
    // Questionnaire answers are ordinary chat history and do travel.
    expect(text, contains('sushi'));
  });

  test('rows are exported as text for older apps, with the object next to '
      'the fallback', () async {
    final data = await buildBackupData(source);
    final rows = {
      for (final m in data['messages']! as List) (m as Map)['id'] as String: m,
    };
    final request = rows['r1']!;
    expect(request['type'], 'text');
    expect(request['body'], contains('please update the app'));
    expect(request['form'], isA<Map>());
    final summary = rows[formSummaryId('r1')]!;
    expect(summary['type'], 'text');
    expect(summary['body'], '🔒 Sent: OpenAI key');
    expect((summary['formSummary'] as Map).containsKey('answers'), isFalse);
    final plain = rows[formSummaryId('r2')]!;
    expect(plain['body'], 'Sent: Lunch');
    expect((plain['formSummary'] as Map)['answers'], {'pick': 'sushi'});
  });

  test('restore brings the rows back as forms and summaries', () async {
    final data = jsonDecode(jsonEncode(await buildBackupData(source)));
    await importBackup(target, data);
    final byId = {
      for (final m in await target.select(target.messages).get()) m.id: m,
    };
    expect(byId['r1']!.type, formMessageType);
    expect(FormRequest.tryDecode(byId['r1']!.body)!.sensitive, isTrue);
    expect(byId[formSummaryId('r1')]!.type, formSummaryMessageType);
    final restored = FormSummary.tryDecode(byId[formSummaryId('r1')]!.body)!;
    expect(restored.sensitive, isTrue);
    expect(restored.answers, isEmpty);
    expect(FormSummary.tryDecode(byId[formSummaryId('r2')]!.body)!.answers, {
      'pick': 'sushi',
    });
    for (final m in byId.values) {
      expect(m.body ?? '', isNot(contains(secret)));
    }
  });

  test('a bad form object in a backup keeps the text; the restore never '
      'fails', () async {
    final data =
        jsonDecode(jsonEncode(await buildBackupData(source)))
            as Map<String, dynamic>;
    for (final m in data['messages'] as List) {
      if (m['id'] == 'r2') (m['form'] as Map)['fields'] = 'nope';
      if (m['id'] == formSummaryId('r2')) (m['formSummary'] as Map)['v'] = 9;
    }
    await importBackup(target, data);
    final byId = {
      for (final m in await target.select(target.messages).get()) m.id: m,
    };
    expect(byId['r2']!.type, 'text');
    expect(byId[formSummaryId('r2')]!.type, 'text');
  });
}

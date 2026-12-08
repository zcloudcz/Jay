import 'package:calltype/features/chat/chat_controller.dart';
import 'package:calltype/features/chat/pins.dart';
import 'package:calltype/features/chat/reactions.dart';
import 'package:calltype/features/forms/form_summary.dart';
import 'package:calltype/features/notifications/notification_content.dart';
import 'package:calltype/features/search/message_search.dart';
import 'package:calltype_core/storage/database.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/localized_app.dart';

/// Where a form (and above all its values) must NOT show up: search,
/// notifications, quotes, reactions, pins (spec 2026-12-08-bot-forms
/// section 7). Forwarding and copying are gated in the message menu of
/// the chat screen (`isForm` in `_actions`); that menu has no automated test
/// yet, see docs/acceptance/bot-forms.md.
void main() {
  final form = FormRequest(
    id: 'f',
    title: 'OpenAI key',
    fields: const [
      BotFormField(id: 'k', label: 'Key', type: FormFieldType.secret),
    ],
    expiresAt: DateTime.utc(2030),
  );

  Message row(String type, String body) => Message(
    id: 'm',
    conversationId: 'c',
    senderId: 'bot',
    body: body,
    type: type,
    status: 'delivered',
    createdAt: DateTime.utc(2026),
    forwarded: false,
    deleted: false,
  );

  test('form rows are not searchable', () {
    expect(searchableTypes, isNot(contains(formMessageType)));
    expect(searchableTypes, isNot(contains(formSummaryMessageType)));
    expect(searchableText(row(formMessageType, form.encode())), isNull);
    expect(
      searchableText(row(formSummaryMessageType, '{"title":"x"}')),
      isNull,
    );
  });

  test('a notification names a form only generically', () {
    final text = notificationText(
      l10n: l10nEn,
      kind: NotificationKind.message,
      title: 'Bot',
      previews: true,
      preview: const MessagePreview.label(PreviewKind.form),
    );
    expect(text.body, l10nEn.notificationForm);
    expect(text.body, isNot(contains('OpenAI')));
  });

  test('a quote of a form shows its title, never the JSON', () {
    final quote = ChatController.replyPreviewOf(
      row(formMessageType, form.encode()),
    );
    expect(quote, '📝 OpenAI key');
    final summary = FormSummary(
      formId: 'f',
      requestId: 'm',
      title: 'Lunch',
      state: BotFormState.submitted,
      sensitive: false,
      answeredAt: 1,
      answers: const {'pick': 'sushi'},
    );
    final quoted = ChatController.replyPreviewOf(
      row(formSummaryMessageType, summary.encode()),
    );
    expect(quoted, 'Lunch');
    expect(quoted, isNot(contains('sushi')));
  });

  test('forms cannot be reacted to or pinned', () {
    for (final type in [formMessageType, formSummaryMessageType]) {
      expect(reactableTypes, isNot(contains(type)));
      expect(pinnableTypes, isNot(contains(type)));
    }
  });
}

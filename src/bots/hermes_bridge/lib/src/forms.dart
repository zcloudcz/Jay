import 'package:calltype_bot/calltype_bot.dart';

/// Forms for Hermes (spec 2026-12-08-bot-forms section 5, "hermes_bridge").
///
/// Hermes writes `[form: {json}]` on a line of its own, the bridge validates
/// and sends it. The answers come back as text, EXCEPT `secret` and `otp`
/// values: Hermes has no documented safe way to receive a secret from a
/// bridge (its vault is filled by the operator on the Hermes host, and
/// anything in the prompt ends up in its session history), so they go into
/// the bridge's own encrypted file ([BotSecrets]) and Hermes is told
/// `<label> saved as secret:<name>` only.
class HermesForms {
  HermesForms({required this.secrets, this.language = 'en'});

  final BotSecrets secrets;

  /// `en` or `cs`: language of the fallback text an old app shows.
  final String language;

  /// Told to Hermes once per conversation, like the reaction hint.
  /// [sensitive]: the turn is an owner's own 1:1 chat, where secrets may be
  /// asked for.
  static String hint({required bool sensitive}) =>
      '(To collect structured answers, put a line [form: {JSON}] in your '
      'reply. JSON: "id" (letters, digits, _ . : -), "title", optional '
      '"description", "submit" and "ttlMinutes" (default 10), "fields": a '
      'list of {"id", "label", "type", "required", optional "hint", '
      '"options" (choice and multichoice, 2 to 20 texts), "min", "max"}. '
      'Types: text, multiline, number, choice, multichoice, yesno, date'
      '${sensitive ? ', secret, otp. Passwords, API keys and one-time codes ALWAYS go through a secret or otp field: you never receive those values, only "<label> saved as secret:<name>"' : '. Never ask for passwords or keys in a form here'}. '
      'The answers arrive as the next message.)';

  /// The prompt text for an accepted answer. Saves secret values, never
  /// returns or logs one.
  Future<String> describe(
    BotFormResponse response,
    void Function(String) log,
  ) async {
    final form = response.form;
    switch (response.state) {
      case BotFormState.declined:
        return '[Form "${form.title}" (${form.id}) declined]';
      case BotFormState.expired:
        return '[Form "${form.title}" (${form.id}) expired unanswered]';
      case BotFormState.submitted:
        final lines = <String>['[Form "${form.title}" (${form.id}) answered]'];
        for (final field in form.fields) {
          final value = response.answers[field.id];
          if (value == null) continue;
          if (field.type.isSecret) {
            final name = BotSecrets.nameFor(form.id, field.id);
            try {
              await secrets.put(name, value as String);
              log('Secret $name saved.');
              lines.add('${field.label}: saved as secret:$name');
            } catch (e) {
              // The type only: an error message might quote the value.
              log('Secret $name NOT saved (${e.runtimeType}).');
              lines.add('${field.label}: could not be saved');
            }
          } else {
            lines.add('${field.label}: ${_text(value)}');
          }
        }
        return lines.join('\n');
    }
  }

  static String _text(Object? value) => switch (value) {
    bool b => b ? 'yes' : 'no',
    List l => l.join(', '),
    num n when n == n.truncate() => '${n.truncate()}',
    _ => '$value',
  };
}

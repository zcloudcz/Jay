// ---------------------------------------------------------------------------
// data_note.dart - the operator's data note for the `ask:` disclosure
// ---------------------------------------------------------------------------
// Contract: arch-canvas-search-ask.md 3.3, arch-steering-model.md 2.2.
//
// WHY the operator declares it: an `ask:` excerpt (other people's messages)
// stays in a Hermes session or an A2A agent's context for as long as that
// backend keeps it, and the bridge cannot shorten that. The app shows the
// declaration before the user confirms the disclosure; without one it says
// "unknown".
// ---------------------------------------------------------------------------

import 'package:calltype_core/network/bot_dtos.dart';

/// Environment names of the data note.
const dataProcessingEnv = 'BOT_DATA_PROCESSING';
const dataRetentionEnv = 'BOT_DATA_RETENTION';

/// The data note from [env]: null when neither variable is set (nothing is
/// published, the app shows "unknown" as for an old bot); a missing one of
/// the two is `unknown`. Throws [FormatException] naming the variable for a
/// value outside the contract, so a typo fails at start instead of
/// publishing a wrong promise.
BotRunDataNote? dataNoteFromEnv(Map<String, String> env) {
  final processing = env[dataProcessingEnv]?.trim().toLowerCase() ?? '';
  final retention = env[dataRetentionEnv]?.trim().toLowerCase() ?? '';
  if (processing.isEmpty && retention.isEmpty) return null;
  final p = processing.isEmpty
      ? BotDataProcessing.unknown
      : BotDataProcessing.fromWire(processing);
  if (p == null) {
    throw FormatException(
      '$dataProcessingEnv must be local, remote or unknown, not "$processing".',
    );
  }
  final r = retention.isEmpty
      ? BotDataRetention.unknown
      : BotDataRetention.fromWire(retention);
  if (r == null) {
    throw FormatException(
      '$dataRetentionEnv must be none, session, stored or unknown, not '
      '"$retention".',
    );
  }
  return BotRunDataNote(processing: p, retention: r);
}

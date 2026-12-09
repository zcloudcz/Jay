// The `jay` command (arch-agent-api.md 5): `jay init`, `jay run` (the
// daemon), `jay mcp` (MCP stdio server), `jay doctor` and one command per
// method of the agent API. See README.md.
import 'dart:io';

import 'package:jay_agent/src/cli.dart';

Future<void> main(List<String> args) async {
  final code = await runJayCli(args);
  await stdout.flush();
  exit(code);
}

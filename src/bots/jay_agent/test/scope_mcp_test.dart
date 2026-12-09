// The scope tests of scope_test.dart again, every tool call through the MCP
// server behind `jay mcp` instead of a direct JSON-RPC request (arch-agent-
// api.md 8: "EVERY scope test runs twice"; AC-G10 through MCP). Methods
// that are not MCP tools (bot menus, the event stream) and raw protocol
// checks still go to the socket directly.

import 'scope_test.dart' as scope;
import 'support.dart';

void main() {
  Harness.viaMcp = true;
  scope.main();
}

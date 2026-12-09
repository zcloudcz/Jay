/// Jay agent daemon library (arch-agent-api.md): the method table, the
/// JSON-RPC service with tokens and run scopes, the socket server, the
/// history store and the backend over the calltype_bot runtime. The `jay`
/// CLI and the MCP server are thin clients of the socket.
library;

export 'src/agent_service.dart';
export 'src/backend.dart';
export 'src/bot_backend.dart';
export 'src/cli.dart';
export 'src/client.dart';
export 'src/confirm.dart';
export 'src/daemon.dart';
export 'src/errors.dart';
export 'src/events.dart';
export 'src/exposure.dart';
export 'src/files.dart';
export 'src/guards.dart';
export 'src/history_store.dart';
export 'src/mcp_server.dart';
export 'src/methods.dart';
export 'src/rules.dart';
export 'src/schema.dart';
export 'src/socket_server.dart';
export 'src/space_ops.dart';
export 'src/tokens.dart';

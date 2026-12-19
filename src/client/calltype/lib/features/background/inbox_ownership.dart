// The web has no isolates and no background push handler: there the UI is
// always the only owner and claiming is a no-op.
export 'inbox_ownership_stub.dart'
    if (dart.library.io) 'inbox_ownership_io.dart';

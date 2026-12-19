// Only Android has a background push handler; the web build must not see
// dart:isolate or the headless database opener.
export 'background_entry_stub.dart'
    if (dart.library.io) 'background_entry_io.dart';

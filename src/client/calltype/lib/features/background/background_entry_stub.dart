/// Web stand-in of `background_entry_io.dart`: no background handler.
Future<bool> handleMessagePush(Map<String, Object?> data) async => false;

/// Web stand-in: there is no system call screen to decline from.
Future<void> declineRingHeadless(String callId) async {}

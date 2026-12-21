import 'package:calltype_core/network/api_client.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../app/router.dart' show chatControllerFor;
import '../../core/diag/device_model.dart';
import '../../core/diag/diag.dart';
import '../chat/attachment_media.dart';
import '../chat/chat_controller.dart';
import '../chat/message_sender.dart';
import '../chat_list/chat_list_controller.dart';
import '../contacts/contacts_controller.dart';
import '../devices/device_service.dart';
import 'package:calltype_core/media/media_info.dart';
import 'bug_report.dart';
import 'os_info_io.dart' if (dart.library.js_interop) 'os_info_web.dart';

/// The [BugReportService] of the running app, for the "Report a bug"
/// screen (UI by Codex). Reads the app's providers; holds no state besides
/// the service's own rate limit, so the screen keeps one instance while it
/// is open.
BugReportService bugReportService(BuildContext context) {
  final api = context.read<ApiClient>();
  final contacts = context.read<ContactsController>();
  final chats = context.read<ChatListController>();
  return BugReportService(
    snapshot: () async =>
        await Diag.current?.snapshot() ?? const DiagSnapshot([]),
    findByHandle: api.findDeviceByHandle,
    selfDeviceId: context.read<DeviceService>().directory.selfDeviceId,
    platform: kIsWeb ? 'web' : defaultTargetPlatform.name,
    osVersion: osVersionText(),
    deviceModel: DeviceModel.code,
    openConversation: (deviceId, handle) async {
      // Same steps as adding the bot by its handle: contact, then chat.
      await contacts.addContact(
        ContactPreview(deviceId: deviceId, handle: handle, isBot: true),
      );
      await chats.createDirectConversation(deviceId);
    },
    sendFile: (deviceId, name, bytes) async {
      // Encrypted media for every size (inline files stop at 256 KiB): one
      // path, resumable, and the key travels only inside the message.
      final sender = chatControllerFor(context, deviceId);
      try {
        await sendReportFile(sender, name, bytes);
      } finally {
        sender.dispose();
      }
    },
  );
}

/// Sends the report file through the chat pipeline of [sender].
///
/// Returns when the message is sent or waits for the automatic resend
/// (offline, a full quota: it goes out later, the screen may close).
/// Throws when it can never be sent as it is (review 2 of 1.9.0: the
/// chat pipeline keeps such a failure to itself as a red bubble, and the
/// report screen said "sent" and closed instead of offering Share).
Future<void> sendReportFile(
  ChatController sender,
  String name,
  Uint8List bytes,
) async {
  final outcome = await sender.sendMedia(
    PickedMedia.bytes(name, bytes, mimeType: 'application/gzip'),
    kind: MediaKind.file,
  );
  if (outcome == null || outcome.status == SendStatus.permanent) {
    throw PermanentSendError(outcome?.reason ?? 'not_sent');
  }
}

/// "Share" for a report: the system share sheet on phones, a download on
/// web, a save dialog on desktop. The file is readable outside Jay; the
/// screen says so. True unless the user dismissed it.
Future<bool> shareBugReport(BugReport report, {Rect? origin}) async {
  const mime = 'application/gzip';
  final Uint8List bytes = report.bytes;
  final mobile =
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);
  if (mobile) {
    final result = await SharePlus.instance.share(
      ShareParams(
        files: [XFile.fromData(bytes, name: report.name, mimeType: mime)],
        sharePositionOrigin: origin,
        fileNameOverrides: [report.name],
      ),
    );
    return result.status != ShareResultStatus.dismissed;
  }
  final target = await FilePicker.saveFile(
    fileName: report.name,
    bytes: bytes,
    mimeType: mime,
  );
  // The web download has no target to report back; it started.
  return kIsWeb || target != null;
}

import 'dart:io';

import 'reconnect_triggers.dart' show NetworkChangeWatcher;

/// The device's addresses as one comparable string. An interface that
/// comes, goes or gets another address changes it.
Future<String> networkSignature() async {
  final interfaces = await NetworkInterface.list();
  final parts = [
    for (final i in interfaces)
      for (final a in i.addresses) '${i.name}|${a.address}',
  ]..sort();
  return parts.join(',');
}

void Function() startReconnectTriggers(void Function() onTrigger) =>
    NetworkChangeWatcher(signature: networkSignature, onChange: onTrigger).stop;

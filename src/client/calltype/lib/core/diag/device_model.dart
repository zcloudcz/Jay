import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';

import 'diag.dart';

/// The hardware MODEL of this device as a short code (`samsung_SM-G991B`,
/// `iPhone14_5`), for the diagnostic log and a bug report (spec
/// 2026-12-21, C3 and E1): echo and ringing problems depend on the phone.
///
/// WHY only the model: the user-given device name ("Martin's iPhone"),
/// serial numbers, advertising ids and the browser's user agent identify
/// a person or a single device. They are never read. Web and desktop
/// builds on an unknown platform report nothing.
abstract final class DeviceModel {
  static String _code = '';

  /// Empty until [load] finished, on web and when the platform gave none.
  static String get code => _code;

  /// [raw] as a code of at most 48 characters: letters and digits, every
  /// other run of characters one `_`.
  static String codeOf(String raw) {
    var text = raw
        .replaceAll(RegExp('[^A-Za-z0-9]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (text.length > 48) {
      text = text.substring(0, 48).replaceAll(RegExp(r'_+$'), '');
    }
    if (text.isEmpty) return '';
    // A code starts with a letter ([diagCode]).
    if (!RegExp('^[A-Za-z]').hasMatch(text)) text = 'm_$text';
    // Something that looks like an id (a long run) is not a model.
    return diagCode(text) == text ? text : '';
  }

  /// Reads the model once and writes it to the log. Never throws.
  static Future<void> load({DeviceInfoPlugin? plugin}) async {
    if (kIsWeb) return;
    try {
      final info = plugin ?? DeviceInfoPlugin();
      final raw = switch (defaultTargetPlatform) {
        TargetPlatform.android => await info.androidInfo.then(
          (a) => '${a.manufacturer} ${a.model}',
        ),
        // `iPhone14,5`: the hardware identifier, not the device's name.
        TargetPlatform.iOS => (await info.iosInfo).utsname.machine,
        TargetPlatform.macOS => (await info.macOsInfo).model,
        _ => '',
      };
      _code = codeOf(raw);
    } catch (_) {
      _code = '';
    }
    if (_code.isNotEmpty) Diag.log('app', 'device', {'model': _code});
  }

  @visibleForTesting
  static void setForTest(String code) => _code = code;
}

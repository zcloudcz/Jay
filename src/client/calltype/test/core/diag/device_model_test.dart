// The device model in the log and in a bug report (spec 2026-12-21, C3,
// E1): a short code, never something that could be a name or an id.

import 'package:calltype/core/diag/device_model.dart';
import 'package:calltype/core/diag/diag.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a model becomes a code the log accepts', () {
    for (final (raw, code) in [
      ('samsung SM-G991B', 'samsung_SM_G991B'),
      ('iPhone14,5', 'iPhone14_5'),
      ('Google Pixel 8 Pro', 'Google_Pixel_8_Pro'),
      ('2201117TG', 'm_2201117TG'),
      ('  ', ''),
      ("Martin's \u{1F4F1}", 'Martin_s'),
    ]) {
      expect(DeviceModel.codeOf(raw), code, reason: raw);
      if (code.isNotEmpty) expect(diagCode(code), code);
    }
    expect(DeviceModel.codeOf('x' * 200).length, lessThanOrEqualTo(48));
    // A long run of letters and digits looks like an id: not written.
    expect(DeviceModel.codeOf('a1' * 20), '');
  });
}

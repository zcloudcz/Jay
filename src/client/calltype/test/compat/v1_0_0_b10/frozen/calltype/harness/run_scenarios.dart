// NOT frozen: entry point run by `flutter test harness/run_scenarios.dart`
// from the harness package (see ../../../frozen_b10.dart). The name does not
// end in `_test.dart` on purpose: the app's own `flutter test` must never
// pick this file up and compile it against today's packages.
//
// Input and output paths come from the environment (flutter test passes the
// parent's environment to the test process): JAY_COMPAT_IN is the scenario
// JSON, JAY_COMPAT_OUT receives the result JSON.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'scenario_runner.dart';

void main() {
  test(
    'frozen 1.0.0 build 10 receiver plays the scenarios',
    () async {
      final input = Platform.environment['JAY_COMPAT_IN'];
      final output = Platform.environment['JAY_COMPAT_OUT'];
      if (input == null || output == null) {
        fail('JAY_COMPAT_IN and JAY_COMPAT_OUT must be set');
      }
      final scenarios = jsonDecode(await File(input).readAsString());
      final result = await runScenarios(
        (scenarios as Map).cast<String, dynamic>(),
      );
      await File(output).writeAsString(jsonEncode(result));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

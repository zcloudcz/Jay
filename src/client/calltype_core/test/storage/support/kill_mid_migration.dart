// Helper process for schema11_migration_test.dart: opens the database file
// given as the first argument and kills ITSELF with SIGKILL when the
// migration reaches the step given as the second argument. This is the
// "process killed mid-migration" case: no Dart cleanup, no rollback call,
// SQLite's journal is all that is left for the next start.
//
// Usage: dart test/storage/support/kill_mid_migration.dart <db file> <step>

import 'dart:io';

import 'package:calltype_core/storage/database.dart';
import 'package:drift/native.dart';

Future<void> main(List<String> args) async {
  final file = File(args[0]);
  final killAt = args[1];
  final result = await AppDatabase.open(
    NativeDatabase(file),
    migrationStepHook: (from, step) async {
      if (step == killAt) {
        Process.killPid(pid, ProcessSignal.sigkill);
        // SIGKILL is not instant; never let the migration continue.
        await Future<void>.delayed(const Duration(days: 1));
      }
    },
  );
  // Reaching this line means the step never came: report it to the test.
  stdout.writeln('NOT_KILLED ${result.runtimeType}');
  exit(3);
}

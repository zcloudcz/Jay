/// Typed outcome of opening the local database (package S07 of the spaces
/// work, README "Migration of existing data").
///
/// WHY a result type and not an exception: a failed schema migration must
/// reach the app as data it renders (the recovery surface: retry, export a
/// diagnostic), never as a crash that a generic handler "fixes" by creating
/// an empty database. The database file is left exactly as it was before
/// the failed attempt, so a retry or a newer app version can still upgrade
/// it.
library;

import 'database.dart';

/// Name of the step that runs [AppDatabase]'s fresh-install `createAll`.
const migrationStepCreate = 'create';

/// Step name when the file is at a newer schema than this code (an app
/// downgrade). Nothing is written; the newer app opens it again.
const migrationStepDowngrade = 'downgrade';

/// Step name for errors raised by opening the file itself, before any
/// migration step ran (not a database file, locked, disk I/O).
const migrationStepOpen = 'open';

/// Step that records the new schema version inside the migration
/// transaction, after every `v<N>` step.
const migrationStepCommit = 'commit';

/// Name of the upgrade step that brings the schema to [version].
String migrationStepFor(int version) => 'v$version';

/// Hook called before each migration step runs (tests inject errors or kill
/// the process here). [from] is the schema version the file had.
typedef MigrationStepHook = Future<void> Function(int from, String step);

/// Result of `AppDatabase.open`.
sealed class AppDatabaseOpenResult {
  const AppDatabaseOpenResult();
}

/// The database is open at the current schema.
final class AppDatabaseOpened extends AppDatabaseOpenResult {
  const AppDatabaseOpened(this.database);

  final AppDatabase database;
}

/// Opening or upgrading the database failed. The file is unchanged: same
/// schema version, same rows. Callers must not delete, recreate or replace
/// it; they show the recovery surface and may retry.
final class MigrationFailure extends AppDatabaseOpenResult
    implements Exception {
  const MigrationFailure({
    required this.fromVersion,
    required this.toVersion,
    required this.step,
    required this.errorClass,
    this.cause,
    this.stackTrace,
  });

  /// Schema version of the file; null when the failure came before it could
  /// be read ([step] = [migrationStepOpen]).
  final int? fromVersion;

  /// Schema version this code needs.
  final int toVersion;

  /// The step that failed: `v<N>`, [migrationStepCreate],
  /// [migrationStepCommit], [migrationStepDowngrade] or
  /// [migrationStepOpen].
  final String step;

  /// Runtime type of the error, e.g. `SqliteException`.
  final String errorClass;

  /// The original error, for local logs only. NOT part of
  /// [toDiagnosticJson]: an error message may quote data.
  final Object? cause;
  final StackTrace? stackTrace;

  /// The content-free diagnostic the recovery surface may export: versions,
  /// step and error class only.
  Map<String, Object?> toDiagnosticJson() => {
    'fromVersion': fromVersion,
    'toVersion': toVersion,
    'step': step,
    'errorClass': errorClass,
  };

  @override
  String toString() =>
      'MigrationFailure(from: $fromVersion, to: $toVersion, step: $step, '
      'error: $errorClass)';
}

/// Thrown inside the migration to carry the failing step out of drift,
/// which only rethrows the original error.
final class MigrationStepError implements Exception {
  MigrationStepError(this.from, this.to, this.step, this.cause);

  final int from;
  final int to;
  final String step;
  final Object cause;

  @override
  String toString() =>
      'MigrationStepError(from: $from, to: $to, step: $step, '
      'cause: ${cause.runtimeType})';
}

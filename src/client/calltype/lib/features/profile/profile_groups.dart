import 'package:calltype_core/storage/database.dart';

// Group discovery must outlive chat history. These are only discovery hints;
// CurrentProfileAudience always checks the server roster before granting access.
const profileGroupPrefix = 'profile-group:';

Future<void> rememberProfileGroup(AppDatabase db, String id) => db
    .into(db.backupState)
    .insertOnConflictUpdate(
      BackupStateCompanion.insert(key: '$profileGroupPrefix$id', value: '{}'),
    );

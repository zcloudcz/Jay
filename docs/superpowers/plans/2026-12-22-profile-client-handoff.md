# A1 non-widget runtime and Codex UI handoff

Status: NON-UI runtime implemented and targeted-tested; not release-ready.
Cross-identity cloud-restore adoption is now implemented in 0567dbe9. Reserved
Codex UI and full device/transport acceptance remain. See ui-todo.md for the
consolidated UI package.

Worktree: /home/zahy/src/Jay-wt/v1100
Branch: feat/profile-share
Runtime plus restoration SHA: 0567dbe9 (final combined verification below)
Earlier chunks: 906514a4, bc5d4790, a1229e6b.
No push, deployment, builds, full suites or service restarts were performed.
No AGENTS.md, A2 files, chat_controller.dart, widgets/screens or ARB were edited.
No dependency, DB table, or schema version was added.

## Available provider APIs

Imports are under package:calltype/features/profile/.
main.dart now provides:

- ChangeNotifierProvider<ProfileService>.value: the one app-wide profile service.
- Provider<ProfileDistribution>.value: explicit checked distribution/sync entry.

ProfileService methods:

- Future<void> setPhoto(Uint8List input): bounded orientation-aware center crop,
  512x512 metadata-free JPEG, independent fresh key/object id, persistent
  encrypted candidate, CAS upload, then commit. Any current companion may edit.
- Future<void> removePhoto(): durable monotonic tombstone and server removal.
- Future<ProfileRecord?> own(): current identity's committed state, not pending.
- Future<Uint8List?> photo(String canonicalPrimaryIdentity): authenticated JPEG
  bytes or null for placeholder. The memory LRU is bounded and returns copies.
- Future<bool> hasPending(), Future<void> retryPending(), discardPending().
- ChangeNotifier notifications after committed inbox/restore/local updates.
- cachedPhotoCount / cachedPhotoBytes are non-sensitive diagnostics only.

ProfileDistribution.sync() performs a complete checked pass. main.dart already
owns startup/reconnect, link/list/roster and database-change triggers. The
ProfileRetry scheduler retries failures/missing own capabilities every 30
seconds while connected, with no request to a primary required. UI does not
need to send control messages or construct another runtime.

Do not call receive(), receiveCompanionSnapshot(), store.accept(), or raw relay
methods from widgets. Those are trusted inbox/restore seams, not user APIs.
Never print or attach grant keys, candidate JSON or raw profile records to logs.

## What the runtime does

- ProfileStore.of(db) seals all profile: backup_state values using a separate
  platform-secure-storage key ct_profile_store_key. SQLite remains plaintext.
  Record-name AAD prevents moving a sealed value to another identity/slot.
- Candidates survive upload failures, missing metadata while fully offline,
  app restart and lost HTTP success replies. A stale CAS is not automatically
  rebased over another companion edit. Removal revisions prevent resurrection.
- HTTP downloads cancel at Dio's ingress progress callback. This is necessary:
  Dio eagerly subscribes upstream even when ResponseType.stream is selected.
  Grant size/digest, AEAD context, exact bounded JPEG dimensions are checked.
- Audience is current human contacts plus current group/space members, minus
  live/cached blocks, bots and business auditors. Non-consuming profile lookups
  confirm bot flags. Roster/network failures do not use stale cached membership.
- Effective audience loss rotates key and immutable object id when possible.
  Deleting a contact does not exclude someone still sharing a group/space.
- Every target must advertise profile1. Only named own-identity and checked
  peer-identity silent relays are used. No old-server or primary-only fallback.
- Common foreground/headless inbox handles profile and profile-sync as controls:
  authenticated identity attribution, own-only snapshots, control dedup markers,
  no bubble/contact/chat/message row, unread bump or notification.
- Each holder proactively sends committed own ciphertext and all known peer
  grants to late companions. Each record is sent separately. Successful checked
  relay acceptance is recorded persistently; skipped/failed targets stay retryable.
- buildBackupData/importBackup now carry the optional profiles section. History
  transfer uses those same helpers. Candidates, audience baselines and delivery
  receipts never travel. Bad rows/absent sections are tolerated; newer records
  and removal tombstones win. Own ciphertext is included, not just its URL.
- DeviceService reset-for-linking and verified-revocation wipes delete profile
  rows. Account deletion drains runtime work before wipe/keychain deletion.

## Codex UI work, no runtime duplication

1. Identity/settings avatar editor: pick, preview, manual square crop if wanted,
   then call setPhoto(croppedBytes). The runtime performs final normalization.
   Disable duplicate actions while pending. Add Remove, Retry and Discard.
2. Catch FormatException for invalid/oversized/animated images, ProfileConflict
   for another companion's winning revision, and transport/quota errors. A
   failed operation can still have a durable candidate: inspect hasPending().
   A pending candidate must be retried/discarded before another set/remove.
3. Display photo(primaryIdentity) in chat list/header, group and space member
   lists, mentions and calls, with the existing initials placeholder for null.
   Resolve companions to the canonical primary before looking up an avatar.
   Keep nickname/display-name/handle precedence exactly as MemberNames does.
4. Observe ProfileService notifications and memoize each lookup future until
   identity/revision changes. Avoid starting network work on every widget build.
5. Keep system push and system ringing artwork generic. Do not add a remote URL,
   sender photo, key or profile name to a push/CallKit payload.
6. Add localized UI strings through the normal complete ARB workflow and widget
   tests for set/change/remove, placeholder, pending/error/conflict, companions,
   and nickname-preserving avatar sites. No such widget/ARB work was done here.

## Restore completion and remaining acceptance

1. Cloud archives now carry explicit ownIdentity provenance, resolved from local
   credentials and the companion marker. Explicit cloud restore alone can stage
   adoption onto a fresh primary identity. Retry checks metadata first: any
   server revision (including removal), existing local own state or explicit
   pending edit wins. Otherwise publication uses a fresh key/id/new-owner binding.
   Original ciphertext stays wrapped while offline. History/inbox snapshots and
   archives without provenance cannot request adoption. Seven new restore tests
   cover helpers, adoption, offline restart, lost reply, tombstones, provenance
   and discard. No widget must implement an adoption path.
2. Real BackupController account restore and full history-transfer transport,
   application boot composition, foreground/headless transitions, native/web
   devices and actual server+client interoperability were not exercised in this
   package. The targeted tests use real SQLite, profile encryption and pairwise
   sessions, but fake HTTP/hub infrastructure. Do not claim device acceptance.
3. Cached copies cannot be recalled. Rotation can stay pending when offline or
   quota-limited; until replacement succeeds, the old server object still
   exists. UI/help must not promise instant revocation of previously shared data.
4. No full-suite/release check was run, per task scope. Existing server/protocol
   tests were not rerun because their implementation was untouched.

## Initial runtime verification and final continuation verification

From src/client/calltype:

flutter test --no-pub \
  test/features/profile/profile_runtime_test.dart \
  test/features/profile/profile_integration_test.dart \
  test/features/profile/profile_distribution_test.dart \
  test/features/profile/profile_api_test.dart \
  test/features/profile/profile_companion_test.dart \
  test/features/profile/profile_retry_test.dart \
  test/features/profile/profile_audience_test.dart -r expanded

Initial result: 32 passed, no failures or skips. Final continuation reran all
profile and sharing tests together: 74 passed on d7c39168, including the seven
new restore tests and four target-policy tests. Log:
/home/zahy/.hermes/cache/scratch/v1100-continuation/targeted-tests.log
Targeted dart analyze covered all new
profile runtime/tests plus main.dart, inbox, backup/import, DeviceService and
SpaceController: no issues found. No short real-time deadlines or sleeps were
added; retry timing tests use fake_async.

The multi-device regression creates a photo before linking the web, queues own
ciphertext and peer descriptors through real pairwise sessions and checked
relays, then makes the holder quiet and removes remote image availability.
The companion still reads its own image locally, retains peer descriptors and
has no chat/contact/message rows. This is not a physical-device test.

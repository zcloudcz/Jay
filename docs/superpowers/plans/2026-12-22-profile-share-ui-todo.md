# Codex Flutter UI package, Jay 1.10.0

Worktree /home/zahy/src/Jay-wt/v1100, branch feat/profile-share. The NON-WIDGET
runtime is implemented and targeted-tested. The feature is NOT release-ready:
all new widgets/screens/ARB strings and foreground lifecycle glue below remain.
Do not replace working runtime code with a second implementation.

Read plan.md, requirements.md (including LATE items), the three 2026-12-22 specs,
a1-ui-handoff.md and a2-ui-handoff.md. The final continuation also adds safe
cross-identity cloud restore and ShareTargetPolicy; their old blockers are closed.
Origin/master was merged as 780875dc BEFORE any continuation work. Its M2 app
hotfix is preserved. No additional origin/master merge is needed for that note.

## A1: identity photo editor and rendering

Existing composition/providers:
  lib/features/profile/profile_runtime.dart, main.dart
  ChangeNotifierProvider<ProfileService>, Provider<ProfileDistribution>

Existing API:
  setPhoto(Uint8List), removePhoto(), own(), photo(canonicalPrimaryIdentity)
  hasPending(), retryPending(), discardPending()

1. Settings/own identity editor on EVERY current own device, including companions:
   select photo, orientation-aware manual square crop, preview, Save/Remove,
   Cancel, progress, offline/retry/discard and conflict/quota/error states.
   Call setPhoto(croppedBytes) for explicit Save; never publish on selection.
   Runtime normalizes to metadata-free 512x512 JPEG, capped at 96 KiB, using
   bounded off-isolate decoding. Do not duplicate encryption/upload logic.
2. Keep the last committed photo visible until publication commits. Pending
   candidates and pending restored-photo adoption survive restart. Inspect
   hasPending() after errors; Retry calls retryPending(), Discard calls
   discardPending(). Disable conflicting set/remove actions until resolved.
   Explain ProfileConflict as another device's winning edit, not a network retry.
3. Build a reusable provider-backed UserAvatar(identityId,name,radius). Resolve
   companions to their canonical primary identity first. photo() returns verified
   JPEG bytes or null, never a public image URL. Observe service notifications,
   memoize each lookup until identity/revision changes, guard mounted/identity
   after awaits, and do not start a fresh network lookup on every build.
4. Initials remain fallback for missing/removed/corrupt/offline photos. Preserve
   stable layout, clipping, accessibility and existing nickname > profile > handle
   precedence. Person images never replace group/space/channel container icons.
5. Wire direct chat list rows, direct chat headers, contact lists/pickers, group
   member rows, space/channel member rows, mention suggestions/chips where an
   avatar is shown, incoming 1:1/group calls and non-video participant tiles.
   Update live on set/change/removal/restore without reopening a screen.
6. Push/system CallKit/system ringing artwork remains generic. Never put a
   photo URL, key, sender profile or photo in a push or fetch one before ringing.
7. Explain audience (human contacts plus current group/space members), blocking,
   cached-copy limits and pending rotations. Removing a contact does not exclude
   someone still sharing a group/space. Do not promise instant revocation while
   offline or quota-limited. Never display/log grant/candidate JSON or keys.
8. Tests: editor set/change/remove/cancel/failure/pending/retry/discard/conflict,
   crop/orientation/bounds, initials fallback and live changes at representative
   chat/member/mention/call sites; nickname preservation and companion edit.
   Runtime already tests encryption, upload, distribution, late companions,
   bounded cache, backup/history and fresh-identity restore: do not fake those
   flows as widget-only acceptance. Real device/account restore still needs QA.

## A2: foreground lifecycle glue, chooser, review and platform adapters

Existing non-widget files:
  features/sharing/share_intake.dart, native_share_intake.dart
  features/sharing/share_send_service.dart, share_runtime.dart
  features/sharing/share_target_policy.dart

1. Construct ONE NativeShareIntake only in the Android/iOS FOREGROUND identity
   session, never background sync/call-only engines. Construct ShareGate initially
   closed, identity = DeviceDirectory.selfIdentityId. Construct ShareSendService
   using the SAME AppDatabase, SecureStorage and persistent MediaService as its
   target ChatController, and canSend = ShareTargetPolicy.forSession(...).canSend.
   Supply session ApiClient/directory, BlockController.isBlocked and existing
   SpaceController to the policy. Policy already refreshes blocks/rosters/space
   state; do not write another permissive chooser-based permission check.
2. Construct ShareRuntime(intake,gate,sender,present,onError), start once, dispose
   subscriptions and intake at session end. UI errors must be localized; do not
   log payload text, paths, captions or raw platform exceptions.
3. SessionOverlay wiring: close synchronously on pause/hidden/inactive and BEFORE
   awaiting AppLock. Only successful unlock/onboarding for the SAME identity may
   activate(onboarded:true,callActive:false). Activate after every foreground
   startup/resume/unlock even without a native hint. Preserve existing biometric
   dialog pause handling. Nothing may read contacts/navigate/preview under lock.
4. Incoming/active calls take priority: callChanged(true) invalidates any chooser
   send lease. On call end revalidate unlock before activate; callChanged(false)
   does not itself unlock. Notification route priority must not stack choosers.
5. Reset/logout/identity switch: close first, dismiss chooser/review, await
   runtime.endSession(discardPending:true) BEFORE assigning a new identity, then
   dispose intake. If cleanup fails, do not rebind the staged share to another
   user. Ordinary navigation/disposal is not implicit discard.
6. present(payload): capture ShareSession before contact lookup or navigation;
   check lease + mounted after every await/post-frame. Use a dedicated Send-to
   chooser, NEVER ForwardDraft (auto-sends). Show recent chats, search by live
   nickname/profile/CT handle and joined writable space channels. Exclude feeds,
   missing/left/archived/read-only targets and blocked direct identities. Selecting
   a target never sends and does not overwrite existing composer/reply/thread.
7. Review: ordered previews/name/size, remove/reorder original item indexes,
   optional text and caption, explicit Send/Cancel. Surface share_failed as an
   error, never a silent partial native batch. Text-only is reviewed/prefilled,
   never automatically sent. No remote URL/image fetches from shared text.
8. Restore sender.loadReview(payload.id) first. An interrupted partial send keeps
   its original target/text/caption/order; offer Retry remaining or Cancel rather
   than retargeting/altering an already-partly-committed batch. ShareReview.text
   is an optional separate message; caption is attached only to the first retained
   file. To use short shared text as a caption, text:'' and caption:payload.text;
   never duplicate it. Caption max 4096 code units, text max 64 KiB UTF-8. Do not
   truncate silently. Native batch max 20 files / 512 MiB / 24-hour expiry.
9. Dedicated target ChatController: same DB/session/directory/MediaService and
   ResendService, threadRootId:null, autoMarkRead:false. Explicit Send calls
   sender.send(payload,review,chat). Returned ids mean durable LOCAL import, not
   delivery. The normal outbox/media sender owns encrypted delivery/offline retry.
   Do not call importSharedMessage or raw send methods from the chooser.
10. Native files stream through XFile, with measured-length checks. Hook existing
    photo preparation/PhotoSendPreview for optional resize/crop before import;
    preserve original staged file/index bookkeeping and normal business media
    restrictions. Do not eagerly read large video/files into RAM.
11. Successful Send -> present returns true. Failure -> keep pending draft and
    return false after error UI. Explicit Cancel -> await sender.cancel(id), then
    true. Closing a route or cancelled unlock is false, not implicit discard.
    Cancellation never retracts already committed messages. Durable per-item
    receipts, atomic message/media handoff, restart cleanup and retry already
    exist; do not resend the whole batch or delete staged files prematurely.
12. Desktop/web drop and binary-image/file paste: user gesture, active unlocked
    composer only, retain ordinary text-paste behavior. Feed the same explicit
    intake/review pipeline, never automatic send. Select and verify multiplatform
    adapters (Windows/macOS/Linux/web, paths with spaces); do not introduce a
    dart:io import into web compilation. Use streaming/private bounded staging.
    Web MemoryMediaStore is NOT reload-durable: implement/document deliberate
    draft/media persistence before claiming web reload recovery. No plugins or
    desktop/web binary ingress adapters have been added in this package.
13. Widget tests: locked cold/warm/resume, auth cancel, call/notification priority,
    chooser suggestion/selection does not send, real review Send/Cancel with mixed
    text/caption/files, partial failure/reopen/retry, composer/reply/thread retained,
    identity-reset cleanup, web/desktop binary vs ordinary text paste/drop.
    Runtime tests already exercise real ChatController E2E recipient decryption,
    SQLite/disk close-reopen, receipts, lease checks and live target policy.

## M1: required channel nickname mention regression

1. In a space CHANNEL, picker and typed @nick resolution must use the SAME live
   MemberNames nickname/profile/CT rules as ordinary groups, including noncontacts.
   Watch LiveMemberNames and use the ACTUAL channel roster (private scopes stay
   private), not just saved contacts. Keep roster updates and live renames.
2. Existing mentions.dart accepts names: MemberNames and
   composerMentionIds(members: Iterable<MentionCandidate>). Pass live.names to
   buildMentionCandidates and the SAME candidates into composerMentionIds from
   MessageInput._mentionsFor. Existing code resolves typed human aliases only
   when supplied, while the old widget path supplies only runBots.
3. Refresh suggestion state in didUpdateWidget on name/roster change. Insert the
   hidden canonical identity id; picked spans win on public-name collisions;
   rendered chips use the viewer's live nickname, including threads.
4. Required widget regression: channel + local contact nickname -> type prefix ->
   suggestion -> select -> send -> persisted/wire mentions contains right identity
   and mentionTokens uses nickname -> rendered chip uses nickname. Cover noncontact,
   profile/CT aliases, rename and collision. channel_mentions_test.dart is only
   model coverage and is NOT this end-to-end widget acceptance.

## M2: preserve the merged app hotfix, audit only remaining display sites

1. Origin/master eebe884b app fix is already merged. features/chat/data_images.dart
   and LinkifiedText split data-URL images and render bounded inline images.
   DO NOT remove that behavior, duplicate the parser or replace it globally with
   the earlier plan's blanket [image] fallback. Add regression coverage only where
   a display surface still bypasses LinkifiedText or handles a legacy malformed/
   oversized data URL unsafely.
2. Audit old saved/restored rows, previews, quoted/reply text and selection/copy.
   Never lay out/select megabytes of base64. Keep normal remote links, plain text,
   captions and mention offsets correct. Use existing bounded image rendering or
   the protocol collapseDataImages [image] fallback as appropriate to the surface.
3. Bot-source conversion to actual E2E file attachments is implemented already
   at the shared calltype_bot choke point for all bridges. Do not reimplement in
   UI or individual bridges. Future release requires BOT_BUNDLES=1 BOT_IMAGES=1.

## Localization, release and external acceptance

All new labels/errors/help/semantics must use localized ARB keys with @description
in English and translations in all 19 ARBs. Generate l10n, untranslated report
must be {}. No hardcoded Text strings. Read flutter-app-testing.md before widget
tests; run only added/touched tests in this package, real-time limits >=500 ms,
no full suites/builds/fixed sleeps. No em dash. No AGENTS edits, pushes, deployment
or restarts without a separate instruction.

Android/iOS staging source was not built by request. Real share-sheet/device
flows, Android single-engine behavior, Swift compilation, signing/App Group,
manual reopen and TestFlight remain NOT_RUN. iOS needs regenerated Runner and
ShareExtension provisioning, the App Group and IOS_SHARE_PROVISION_PROFILE_BASE64
in apple-testflight. No credentials were changed. Web/desktop clipboard/drop and
reload persistence require actual browser/native checks. Full app boot and real
cloud account restore/history transport acceptance remain QA, not proven by a
helper/unit test. The owner applies agents-md-patch.md manually; AGENTS.md is
unchanged. No release was performed.

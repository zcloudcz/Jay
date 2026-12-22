# Share into Jay, 1.10.0

Status: Native staging, foreground intake, explicit review and durable local
handoff are implemented. Physical devices, production browser storage, signing
and TestFlight still require acceptance.

## Shared ingress contract

Method channel jay/share: pending returns ready manifests in FIFO order;
clear(id) removes one staged batch; changed is an availability hint, never a
payload. Scan on foreground startup and every resume. Only foreground UI may
construct the Dart adapter or call pending. ShareGate must be closed
synchronously on pause and before async unlock checks; only resumed, onboarded,
unlocked identity sessions without a ringing/active call can present.

Manifest v1: {v:1,id:canonical-lowercase-UUID,createdAt:UTC-ms,text,items:[
{path:absolute-private-path,name:sanitized-display-name,mime,size:measured-bytes}],
error?:share_failed}. The on-disk native manifest uses file relative to its
batch directory instead of path; the bridge validates paths and supplies path.
20 items, 64 KiB UTF-8 text, 512 MiB aggregate pending storage/batch, 24-hour
expiry. These conservative staging bounds are intentionally below native media's
5 GiB limit. No partial batch on copy/limit failure; native errors are visible.
Temporary plaintext is backup-excluded and removed by clear or expiry.

ShareCoordinator serializes presentations and rechecks session/lock after
listing and before each presentation. A successful durable import is cleared
even if a lock follows; failed native cleanup retries without presenting the
already-imported batch again in that coordinator. Across process restart the
send layer persists durable batch/item receipts, described below.

## Android

Exported no-engine ShareActivity accepts ACTION_SEND and SEND_MULTIPLE (*/*).
It copies granted content URIs off-thread before finishing, rejecting file://,
Jay-owned providers, unsafe display names, excessive counts/bytes, missing
permissions and empty data. URI extras and ClipData are deduplicated preserving
order. noBackupFilesDir/shares stores numbered files and atomic final manifests.
A separate trampoline launches/reuses MainActivity with NEW_TASK, CLEAR_TOP,
SINGLE_TOP rather than creating a second Flutter engine in the source task.
MainActivity notifies changed for warm intents; cold starts scan pending.

## iOS

Minimal ShareExtension target cz.zcloud.jay.ShareExtension and App Group
group.cz.zcloud.jay. It streams file representations inside provider callbacks,
stages text/URLs and numbered private files, atomically writes a final manifest,
then visibly tells the user to open Jay. No private responder-chain launch and
no Flutter/keychain/DB in the extension. Runner installs JayShareChannel only
from the implicit scene engine; pending refuses background access.

Both Runner entitlement files and extension entitlements declare the App Group.
The embedded extension has version values from Flutter/Generated.xcconfig only,
not Runner's Pods linker config. add_share_extension.rb generated the target and
placed Embed App Extensions before Thin Binary; xcodeproj parsed the result.
This is structural validation, NOT a Swift build, signing or device test.

TestFlight workflow requires IOS_SHARE_PROVISION_PROFILE_BASE64 in environment
apple-testflight and regenerated IOS_PROVISION_PROFILE_BASE64 with the App Group.
Both must match team/certificate, be unexpired and include the group; Runner
still needs production APNs. Export maps both profiles and only the two targets
get manual signing. No portal provisioning, secrets writes, builds or uploads
were performed. iOS acceptance remains unverified until TestFlight.

## Implemented durable non-widget handoff

ShareSendService accepts an explicit ShareReview and dedicated target
ChatController. Original file indexes preserve removal/order; optional text is a
separate message, caption (max 4096 code units) belongs to the first retained file.
Normal ChatController E2E send/media paths handle delivery, including offline
outbox retry. Existing composer/reply/thread drafts are untouched.

Per-item receipt and local message/media rows commit in one SQLite transaction.
Reserved ids and completion markers prevent duplicate import after partial
failure, process restart, native cleanup failure or deletion of a committed row.
Review text/caption/target/order stays in SecureStorage, not plaintext SQLite.
No receipt/review enters app backup/history. Expiry/cancel removes staged/review
state, not committed messages. Outgoing web storage is described below.

ShareRuntime owns coalesced hints and lifecycle leases: closing invalidates
in-flight send even if unlock happens again before an await finishes. End-session
cleanup completes before switching identity. Widget owner must wire lock/call/
lifecycle inputs and explicit chooser/review; no widget glue is implied here.

ShareTargetPolicy.forSession(...).canSend reads current conversation, live block
list, group roster and refreshed space channel state. It denies missing/left/
archived/public/blocked/unready targets and stale offline permission, and detects
a standalone group moved into a space. Existing business/companion restrictions
remain. The send service rechecks policy after file import before commit.

## Foreground UI and desktop storage

SessionOverlay opens the identity-bound runtime after unlock and onboarding.
Losing focus invalidates review and send leases and dismisses the review.
An already unlocked desktop window may still stage a file dropped from another
window while inactive. Only the current composer can accept the drop. Paste,
target lookup and review wait for focus. Hidden, paused, locked, call,
notification and identity transitions revoke staging leases too, even if the
window immediately reopens. The stored foreground owner protects native drafts
across interrupted identity switches. Explicit reset drains staged work before
changing identity. A failed cleanup cannot prevent a verified device revocation.
The previous owner remains recorded and the new session cannot present those
drafts until cleanup succeeds.

The chooser uses the current target policy, with block and space evidence
shared within one scan only. A 429 pauses the scan at the same row for
Retry-After (60 seconds by default, at most three waits of up to five minutes
each). Earlier results remain searchable. Manual Retry continues at that row
after exhaustion. Each explicit send still revalidates permissions.
Short text accompanying files starts as a caption. Longer text starts as a
separate message. Resizing stores original item indexes in the secure review
and regenerates the JPEG from the staged original on retry.

On Windows, macOS and Linux the composer accepts desktop_drop files and
pasteboard file paths or image bytes. On web the composer accepts dropped
blobs and clipboard files via a user paste event. A picked web file resolves
its object URL once and streams 1 MiB slices from that Blob. The drop handler
releases object URLs when staging finishes or fails. Plain text follows the
normal editor path. Thread composers accept plain text paste and use their
attachment picker for files. Binary paste and drop are disabled there because
share review can only address the main conversation.

A desktop or browser session stages one batch at a time,
with random private folders and a secure identity-scoped manifest. A pending
batch must be resolved before another can replace it. The composer and its
reply and thread state remain independent of this review.

Web staged files and outgoing media persist in origin-local IndexedDB
(jay-media-v1) as 1 MiB chunks, subject to browser quota, eviction, clearing
site data and private browsing. Local plaintext has the browser origin's
protection. Received downloads remain in memory. An incomplete staging journal
is cleaned on the next scan. Cancel, expiry and reset clean uncommitted copies.
Account deletion clears the media database. The current FIFO batch has one editable
snapshot per identity in SecureStorage (`ct_share_edit:<identity>`). Each edit
queues a serialized save of target, text, caption, ordered original indexes
and resize choices. Reopening waits for pending writes and requires a fresh
unlocked lease and matching batch. Cancel, completion, expiry and identity
reset clear the snapshot. Autosave creates no send receipt. After Send the secure
review and per-item receipts govern retry. Browser reload recovery needs testing in real browsers.

Tests: share_intake_test.dart, share_send_service_test.dart and
share_target_policy_test.dart cover manifest/gate/native channel, actual E2E
sender plus recipient decryption, SQLite/disk close-reopen/partial recovery,
receipt atomicity, lock/call/session reset, cleanup, streaming length checks and
current target policy. ios/ci/test_check_share_profiles.py validates provisioning
contracts. Physical sharing, Android single-engine behavior, Swift compilation,
signing and actual desktop/web clipboard/drop remain NOT_RUN. Widget and
storage tests cover explicit review, cancel, locks, calls, clipboard gestures,
chunked storage reopen and recipient decryption with test infrastructure.

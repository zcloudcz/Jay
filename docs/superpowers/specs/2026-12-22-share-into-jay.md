# Share into Jay, 1.10.0

Status: native staging adapters and tested Dart manifest/foreground coordinator
implemented. The chooser, review/send UI and runtime lifecycle wiring are NOT
implemented here. There is no automatic send or destination in native ingress.
Desktop/web binary paste/drop adapters and durable per-item send receipts remain.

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
send layer still needs durable batch/item receipts (not implemented).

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

## Remaining UI/runtime integration

Follow ui-todo.md in the external implementation handoff. Do not release these native
share registrations without the unlocked chooser/review and explicit Send flow.
Images use existing photo preparation; files/video use normal E2E sendMedia or
small-inline-file paths. Never forward a share automatically on route entry.

Tests: share_intake_test.dart (gate, manifest, native channel, dedupe/cleanup),
ios/ci/test_check_share_profiles.py (provisioning checks). Physical sharing,
Android single-engine behavior, Swift compilation, signing, desktop/web actual
clipboard/drop gestures and E2E receive are NOT_RUN.

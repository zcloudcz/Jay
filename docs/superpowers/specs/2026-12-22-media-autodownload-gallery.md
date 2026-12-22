# Media automatic download and gallery (Jay 1.10.1)

Status: non-UI implementation; UI tracked in the pipeline ui-todo.md.
Owner approval: 2026-12-22, D1-D4 yes. Scope G1-G16. G17 deferred.

## Decisions

| ID | Decision |
| --- | --- |
| M8 replacement | Supersedes M8 in 2026-11-07-encrypted-media.md: foreground automatic download is configurable. Manual tap remains available. |
| D1 | Groups and space channels use automatic image/voice defaults. Threads inherit their conversation. |
| D2 | Images <= 10 MiB and voice <= 2 MiB by default; video/audio/file manual. Images accept only JPEG, PNG, WebP and GIF MIME types. |
| D3 | Gallery dwell on a current image for 300 ms expresses download intent, including in a Manual chat. Video requires a button. Expiry/platform limits still apply. |
| D4 | Preferences are per device, included in backups/history archives, with no live cross-device settings sync. |
| Safety | Deleted, draft, expired, above-platform-cap media never auto downloads. Unknown direct senders default to manual. Own-identity copies are trusted like contacts. |
| Overrides | Manual always wins for policy downloads. Auto bypasses only stranger exclusion, never kind/size/MIME/expiry/platform limits. |
| Queue | Two workers, newest-first, max 50 pending ids, media-id dedupe shared with manual transfers. Retry failed after 30 s, 2 min, 10 min; then manual Retry. Damaged and expired never retry automatically, including when a manual retry sets that phase while automatic work is waiting or validating. |
| Lifecycle | Foreground runtime only. Pause cancels running auto downloads, retains verified partial files, resume continues. Never construct in background sync. Account wipe suspends downloads until the replacement identity opens; restore the current lifecycle then, without requiring a background/foreground transition. |
| Trigger | Committed received-media callback, current chat scope load, foreground resume, hub reconnect. Catch-up scans only the most recent 72 hours; scan the chat once after its initial scope load, not on subsequent attachment snapshots. No message-table watcher on restore. |
| Web memory | 200 MiB automatic budget including in-flight and partial reservations. Evict least recently used unpinned automatic files, never manual copies or displayed pages. Refuse admission if no reclaimable room. Eviction invalidates MediaService local status and suppresses further policy downloads of that id for the session. Explicit Download and gallery intent remain available within their existing limits; identity wipe clears suppression. |
| Gallery | Chronological scoped inline image + relay image/video items, including undownloaded/expired pages. Inline items retain encoded descriptors only; attachment bytes are decoded on demand in the three-page window, not retained in the source. Key selection by message id; append arrivals without shifting current selection. |
| UI | PageView, keyboard and desktop/web edge buttons, per-page zoom; max 3 decoded pages; one active video controller, pause/dispose on page leave. Single-item wrappers remain. |

## Local storage and APIs

No server, wire format, endpoint, dependency or drift schema change.

backup_state:

    media_autodl:global = {"v":1,"image":10485760,"voice":2097152,"video":0,"audio":0,"file":0,"strangers":false}
    media_autodl:c:<conversationId> = auto | manual

An absent override inherits global defaults. Direct conversation ids are primary
identity ids; group and channel ids are unchanged; never use thread-root ids.
Invalid globals fall back to defaults; invalid overrides inherit. Archive field
mediaAutoDownload is an additive list of {key,value} rows. Validate the namespace,
version and values; skip malformed entries and insertOrIgnore so local choices
survive restore. Older readers ignore the field; older archives keep defaults.

MediaAutoDownloadPolicy is pure. MediaAutoSettingsStore watches preferences.
MediaAutoDownloader owns queue/timers/session cancellations. MediaAutoDownloadRuntime
resolves committed database rows, settings, contacts and foreground triggers.
MediaService.download(info, automatic: true) shares its in-flight Future with taps.
The gallery source/session are non-widget models; Flutter UI is a separate package.

## Limits

Downloaded files are decrypted at rest inside the application sandbox. App lock
does not encrypt them. Automatic downloads increase the amount of such local data.
Browser received files remain session-only; refresh loses them, and after the
relay's 72-hour expiry they cannot be recovered. Outgoing IndexedDB staging is
unchanged. No network-type detection: automatic downloads may use mobile data.
Every recipient downloads separately through the relay; automatic downloads may
increase relay egress cost and expose download timing to that server. No sender
notification is added. No Wi-Fi/roaming presets, persistent received web storage,
storage-management screen or call-time pausing in 1.10.1.

## Verification

Focused tests cover policy, settings and archive round trip, bounded scheduler,
retry/cancellation, foreground scan and committed inbox callback, web budget and
gallery models. Widget/localization/navigation tests belong to the Codex UI
package (G8-G15 and widget parts of G16). Full release verification and native iOS
Share Extension work are not claimed by this non-UI package.

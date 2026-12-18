# Jay Spaces UI contract

Draft for R1 through R6, 2026-12-09. The epic contracts in this directory govern wire shapes, storage, authorization, compatibility and server-visible metadata. Labels and logical destinations below describe the UI. Capability and permission checks come from those contracts, including for devices, legacy bridges and managed groups. Use the final epic contracts for all typed states and capability checks.

## 1. Information architecture

- **Home** is the existing private inbox for people, bots and standalone groups. Keep its sort order, previews, pins, mutes, unread counts, contact actions and New chat flow. A bot DM opens like any other DM. Starting one from a bot profile lands in Home.
- **Spaces** contains shared, invite-only spaces. Each has a member directory, canvas, and private group chats called **space channels**. A channel can be in one optional category. Categories organize the visible channel list and confer no access. Threads belong to one channel and derive access from it. Also offer threads in eligible standalone private groups. Direct chats retain inline replies.
- **Updates** retains the separate public broadcast feed, publishing and moderation. Use the existing campaign icon for Updates and a group-chat icon for a space channel. A public broadcast never enters the space channel picker.
- **Search**, **Contacts** and **Settings** remain reachable globally. Bot management lives under Settings > Bots and is reachable from a bot profile when the signed-in identity can manage it. Space members and bot profiles are reachable from the space header and the channel details. Calls, privacy, blocking, reporting, identity and device linking retain their existing entry points.
- Personal folders are deferred. Existing groups stay in Home. A user who is both group admin and space owner/admin may move a standalone non-business group into the space as a private channel with the same audience and existing history. Preview the resulting re-derived roles. For `members_not_in_space`, show the count and direct the user to add those people or bots to the space first. For `non_primary_members`, show the count and route the admin to correct the old member rows by removing and re-adding the corresponding primary identities before retrying.

## 2. Layout and navigation

Use usable layout width in logical pixels, independent of OS and input. At less than 720 use one pane. From 720 to 1099 use navigation/list plus content. At 1100 and above reserve 64 px for the rail, about 248 px for the list, at least 420 px for chat, and at least 320 px for a secondary panel when open. Reflow when minimum widths cannot be met at the current text scale. Scroll panes independently. Resize preserves route, message anchor, draft and read state.

```text
Phone: Spaces hub -> channel list -> chat -> thread (full page)
+----------------------+ +----------------------+ +----------------------+
| Spaces  Search   [+] | | < Studio    Members  | | < Build   Threads   |
| Studio            3  | | Canvas       More    | |           Canvas    |
| Friends              | | v Engineering        | | Pat: Try the build  |
|                      | |   Welcome            | | [Build failure (2)] |
| Home  Spaces Updates | |   Build          3   | | [Message]     Send  |
+----------------------+ +----------------------+ +----------------------+
                                 Thread route
                         +----------------------+
                         | < Build failure  ... |
                         | Build / original     |
                         | Pat: Try the build   |
                         | 2 replies            |
                         | [Reply]        Send  |
                         +----------------------+
```

```text
Tablet: picker via rail/drawer, secondary destination replaces main pane
+----+--------------------+----------------------------------------------+
| H  | Studio     Members | Build / Build failure                [Close] |
| S  | Canvas      [...]  | Original message                              |
| St | v Engineering     | Replies                                        |
| +  |   Welcome         |                                                |
| U  | > Build        3  | [Reply]                                  Send |
+----+--------------------+----------------------------------------------+
```

```text
Desktop/web: stable rail, list, chat and optional secondary pane
+----+--------------------+--------------------------+-----------------------+
| H  | Studio     Members | Build  Search  Threads   | Build failure      x  |
| S  | Canvas      [...]  | Topic / Canvas / More    | Original message      |
| St | v Engineering     | Pat: Try the build       | 2 replies             |
| +  |   Welcome         | [Build failure (2)]      |                       |
| U  | > Build        3  | [Message]          Send  | [Reply]          Send |
| !  |                    |                          |                       |
+----+--------------------+--------------------------+-----------------------+
 H Home, S Spaces directory, St Studio, + Create or join, U Updates, ! Settings
```

On the phone, bottom navigation appears at the three roots, with the space picker one back action from its channel list. Root headers expose Search and a More menu with Contacts and Settings. On larger widths, select a space directly from the rail or search the directory with its full names. A thread, canvas or details panel takes the single secondary slot. Opening another panel preserves the first panel's draft and scroll position. Search is a full screen on phone and an overlay on wider layouts. Settings and creation flows can take the main pane or use a dialog for brief steps. Full-screen calls, app lock and sensitive forms take precedence.

Back closes the topmost dialog, then the active secondary destination, then the conversation, then the current space. Browser back and forward restore the logical destination. Preserve per-destination drafts and scroll independently, without applying focus or read changes to a hidden conversation. Preserve existing chat routes, calls and bot links. A legacy chat link to an eligible placed group resolves to its canonical channel in the new shell. New targets use opaque IDs, resolve after auth and app unlock, and reveal decrypted titles after access and key checks, or show the retained local title in read-only history. Keep query text, composer text, decrypted names and invite credentials out of page titles, analytics, crash reports and persistent browser history. A target with neither permitted local history nor current access gets a generic unavailable screen with Back to Home or Back to Space if still authorized.

## 3. Spaces and membership (R1)

| Surface and entry | Ready actions and resulting state |
| --- | --- |
| Spaces directory via tab/rail | Select, Create space, Join with invite. Use the user's manual order (`Spaces.sortOrder`), local and backed up. Offer drag and keyboard Move up/down. Show each space once across reconnects and aggregate eligible unread channels and threads once. |
| Create space via directory | Enter name, optional emoji and description, and first channel name (editable localized Welcome default). The default channel is open. Review audience and create, then open the default channel after membership is confirmed. Retain the input on recoverable failure and retry the same creation. |
| Join via invite link, paste or QR | Accept the supported web and `calltype://space/...` routes. Preview space name, emoji, description, member count and inviter name when available from the decrypted grant. Keep intent through onboarding. Join, Cancel or Retry on transient failure. Existing membership opens the space without consuming another use. |
| Joining | Show validation and join progress. Successful human join atomically includes the default and every open channel. A bot admitted by invite gets the default channel only. Open `defaultChannelId`. A valid link supplies the current key. Outside link bootstrap, a missing key shows placeholder names with a non-blocking **Names are syncing** hint and Retry sync. Member messaging continues. |
| Channel list | List ordered categories and channels, uncategorized channels at top. Category expand/collapse is personal and preserves unread indication. Show a lock and decrypted title for private channels the viewer belongs to. A private channel listed to an owner/admin outside its membership gets a lock, **Private channel** placeholder, member count and permitted management/delete actions, with no Open action. Omit private rows from other non-members. |
| Space settings | Expose name, emoji, description, category and channel ordering, and `membersCanCreateChannels` (on by default), `membersCanInvite`, `canvasEdit` (admins by default or members), and `botsEditCanvas`. Deleting a category moves channels to Uncategorized after confirmation. Owner can delete the space and transfer ownership. Owner/admin can change the default to an open, unarchived channel. |
| Channel create/edit | Name, description, optional category, and optional topic where allowed. **Open to people in this space** includes all human members. Bots are added separately and shown in the audience review. **Selected members** lists the private audience, including bots. Display the channel's own sealed `state` name, which a permitted creator writes at creation, including for open channels. Review audience changes and explain that new members receive only messages from their membership onward and that received copies remain. |
| Channel lifecycle | Offer archive, restore, delete and visibility changes only with effective authority. Archived channels are read-only (`channel_archived`). The default channel cannot be archived, deleted or made private (`default_channel`); point to Change default channel. Visibility changes show progress until staged rekey commits. Opening a private channel adds every human member atomically if admission succeeds. When closing an open channel, explain that former viewers can retain the name and canvas they already received. |
| Members and channel details | Show People and Bots, authenticated identity, role and eligible actions. Human membership in open channels follows space membership (`open_channel`); leave or remove at space level. Manage bots individually in open or private channels. A bot cannot be promoted to admin (`bot_cannot_be_admin`) and can own a space it created, with a BOT label on the owner row. A sole owner must transfer before leaving (`owner_must_transfer`). A late joiner sees **Messages from before you joined are not available** with the membership boundary from `joinedAt`. |
| Invites | Members create invites when `membersCanInvite` allows. Default 7 days and 25 uses; owner/admin can select no expiry. Expose `allowBots` (off by default), expiry, uses/maxUses, and up to 50 active invites. Owner/admin see all rows; other creators see their own. Show Copy, Share and QR only when `hasSecret` and the invite is usable. For the viewer’s own invite without a secret, explain that it can be shared from the device that created it. Other creators’ links are unavailable. Stale rows stay paused until the device with the secret re-wraps them. Allow Revoke with confirmation for creator, owner or admin. |
| Bot roster and mention lookup | Show the same authorized roster to all space members, including offline bots. Unknown profile shows a bot badge once membership identifies it, handle where available and name loading state. Use the identity and access checks from the directory when adding a bot. Explain the content and canvases it can access and that a model provider may process them. A permitted member can add a missing bot from the mention picker, then mention after access is confirmed. Others can contact an owner, admin or channel manager as applicable. Bot membership and command authorization are separate. |
| Leave or remove | Confirm scope and future access loss. Remove the affected live destinations and preserve local history and last-known titles as read-only, with **You are no longer a member**. Clear affected keys, cached canvas text and drafts. Local search still opens retained history; ask excludes it. Confirm membership before restoring live access. |

Use **owner**, **admin** and **member** for space roles, **channel manager** for the channel creator or a successor assigned by the contract, and **group admin** for standalone groups and thread permissions. Bind each action to its effective permission. Every linked device can create and join spaces and has the same management actions as the identity it belongs to. On stale permissions, refresh and preserve ordinary drafts only while access permits.

Separate a malformed link from the unified `invite_not_found` state (**This invite is no longer valid**). Map `space_full`, `space_device_limit`, `bots_not_allowed`, `business_conversation_required` and 429 to concrete guidance. For 429 show a retry delay when available. Show remaining capacity where counts are available at Create, Join preview, Add member/bot, Create channel and Create invite. Limits are 100 members, 50 unarchived channels, 20 spaces owned, 50 joined, 50 active invites and 256 devices per channel. Map `space_limit`, `channel_limit`, `invite_limit` and `fanout_too_many_devices` to the relevant limit, including **Too many devices in this channel** at send.

When `rekeyPending` is set, show that key rotation delays edits that write blobs and new invites for the affected scope. Show the start time where available, and a recovery hint to an eligible rotator. Membership-authorized reading, joining and messaging remain available.

```text
+----------------------------+  +----------------------------+
| Join Studio                |  | Studio / Members           |
| Invited by Pat             |  | [People] [Bots]     [Add]  |
| 12 members                 |  | Build bot       Member    |
| [Cancel]            [Join] |  | [Profile]       [Actions] |
+----------------------------+  +----------------------------+
```

## 4. Conversation and threads (R1)

The channel header shows its encrypted name and optional short topic, with details, Canvas, Threads and Search actions. Channel timeline keeps quotes, attachments, pins, mentions, bot buttons, polls, reactions, forms and delivery states. Show a thread row under the visible root message: title, localized reply count, latest activity and unread indicator. The row opens the thread. Ordinary Reply still quotes in the same timeline; **Start thread** in the message menu opens a name field and root preview, then opens the thread with focus in its reply composer. One thread per eligible root. If creation races, open the existing thread and retain the draft. Unsupported roots and bot-authored sensitive form content never become a thread context preview.

Threads shows Active and Archived lists, newest activity first with stable tie break. Include root or **Message unavailable**, parent breadcrumb, replies, in-thread `thread-event` lines and its own composer. Capable clients show replies only in the thread. Quoting a reply opens its thread, and Start thread on a reply resolves to the same thread. Business conversations have threads disabled. The thread creator or group admins can rename, archive or reopen per `canRename` and `canArchive`. Show the localized **Thread** title when the title is absent. An implicit thread with no known creator reserves rename to group admins. A reply whose root and start are both missing can open a provisional thread with a root tombstone. Apply the 200-row per-conversation cap from epic B. Beyond it, replies to new unknown roots appear in the parent timeline until the thread can be resolved. On an archived thread with write access, keep the composer and show **Replying reopens this thread**. Before sending a queued draft revalidate access and current archive state. An archived channel blocks sends to its threads too.

Bots advertising `threads1` use the originating thread, with its root when present, its turns, and applicable topic and canvas context. For a bot without `threads1`, keep normal addressing and explain that its reply appears in the parent timeline. In a bot thread, tell people that every human message addresses the bot without needing a mention.

Maintain separate channel and thread unread counts. Advance read state only when the unlocked, focused timeline displays messages or via Mark as read (per conversation or per thread). Opening the channel or Threads list leaves thread unread intact. Aggregate attention badges without counting the same message twice. Thread settings are **Participation** (`default`), **All replies** (`all`) and **Muted** (`none`). Participation is derived from creating the thread, authoring the root, posting or being mentioned. Apply channel mute before local notifications. Every thread retains its own unread count, while attention and badges follow epic B. Offline pushes follow sender-side participation and collapse at conversation scope. All replies cannot wake an offline non-participant, and an offline participant may still receive a generic push while Muted. Resolve the thread after sync and decryption when possible, otherwise open the channel and surface unread threads.

## 5. Agent controls (R2 through R4)

### Delegation and isolation

`Settings > Bots > [bot] > Delegation` shows the root owner and key fingerprints, verification, mode, signed grants, last applied time and relay/device progress. Offer signing, editing, revoking one or all grants, and resending on every device of the root owner that holds the signing key. In 1.5.0 that is the primary only (the copy of the key to linked devices, C2, is deferred to 1.6.0, `../2026-12-17-any-device-management.md`): a linked device shows the list read only, with no notice. From 1.6.0: until the key arrives, explain how to sync it. Refresh the snapshot on resume. A mismatched pinned key gets a warning and operator recovery guidance. A legacy static owner sees read-only data. If an old runtime never answers, omit delegation controls. Foreign bot access comes from that bot's own run-state `you`, when available.

The grant editor selects an identity, space or group/channel. Explain that a collective grant applies to current members, and distinguish open-channel scope for space grants from separately granted private channels. Review compatible scopes, optional model restriction, allowed location (`in`), DM access (`direct`), expiry and label. Review the proposed migration from legacy mode before signing. Keep operator settings read-only, with separate `groupMembers` and `publicDm` policy switches that can only narrow those settings. Explain remaining implicit access after revocation where the active policy permits it. Public DM admission alone grants no protected actions or sensitive forms.

Render the status of each submitted list version: Pending, Partially applied (device progress), Applied, Applied with delivery pending, or Rejected. Keep the previous applied list: on rejection it remains in force. Explain `bad_signature`, `wrong_bot`, `wrong_owner`, `not_canonical`, `stale_version`, `clock_skew` (show `botTime`), and `invalid_grant` with safe actionable detail. Keep failed edits for correction and use the same signed version for resend. Show expiry on applied rows. Revocation submits a new list and shows pending status until all devices apply; remove revoked rows from the applied list after confirmation, preserving bot identity and chats.

In the owner view show the last reported `isolation` mode, backend and probe time when available. Label `verified` **Isolation verified** with the reported time, `unisolated` **Isolation disabled** with the contract's tool and sensitive-data limitations, and `not_applicable` **No local model process**. Missing status shows **Isolation status unavailable** where the owner view is supported. If an offline bridge previously reported a status, show it as last reported. Fail-closed startup diagnostics stay in the operator's `jay doctor` and logs. Keep raw logs, key material and filesystem paths out of the app.

```text
+----------------------------------------------------+
| Settings / Bots / Build bot / Delegation           |
| Taylor (CT-...)   Build only   Ask bot     Active  |
| [View grant]                              [Revoke] |
|                                      [Grant access]|
+----------------------------------------------------+
```

S22 uses local bot contacts as candidates on the Bots page. The authenticated state exchange gates the
delegation route on both root identity and fingerprint. The bridge only answers its enrolled root owner,
so legacy static handles without a matching root get no delegation route or legacy settings. A matching
root in legacy mode can review the first list, and a companion with the matching pinned primary key
can sign once it receives the identity signing key. The grant picker uses local contacts, spaces and conversation titles.
The bot validates current membership at apply time, so a stale picker can produce a recoverable rejection.
A cached isolation report is always labeled as last reported because the state exchange does not signal
live bridge presence. Use a refresh to request new reports.

### Composer and activity

```text
+----------------------------------------------------+
| Thread: Build failure                              |
| Build bot: Working                                 |
| To: @Build bot     [Model: Default] [Effort: Auto]  |
| [Try it again with the debug build              ]  |
|                                    [Send update]  |
+----------------------------------------------------+
```

The addressed bot's composer chip opens a **Model** sheet when the public, unsigned `BotMenu.run` supplies choices. Show the bot's models and its shared effort list, and label both **For this message only**. Default/Auto leave bot defaults in effect. Restrict choices using current `you.model` and `you.models` where known. Changing bots clears the override; with multiple mentions choose one target explicitly. Keep choices with a draft when local validation or delivery fails and on transport retry, and reset after accepted send. If a refreshed menu dropped a choice before send, prompt for a new choice or defaults. The bot may still run with defaults and annotate its reply **Model choice ignored** with the reason (`model_not_allowed` or `unknown_model`).

Show activity per bot and conversation/thread beside the composer and near the relevant message. Query `runs1` on opening and reconnecting; label stale or missing state **Bot status unavailable**. For older bots, mark activity inferred from old reactions or visible progress as approximate, with queue depth and rights unknown. Without those signals, show ordinary delivery only. `runs1` states and results work with `ACK_REACTIONS=off`.

When busy, show the queue count when known and the next-send modes **Send update**, **Queue for next turn** and **Interrupt**, with current behavior and rights from `steer`, `you`, `initiatorIsMe` and `canStop`. Update requests steering; the bot can inject, restart or queue depending on provider and authority. Interrupt cancels the active task and starts the new turn when allowed; a mode denied by the bot can fall back to queue. Carry the known run ID. Live injection keeps the current model/effort; a restarted, queued or interrupted turn may use the per-message choice. Show **Stop** on the active progress message when available, with `/stop` to stop the task and `/stop all` to also clear its queue. Report stopping, stopped, failed, detached and already-ended outcomes, including reported side effects or uncertainty.

Show the sender's typed result after send, separately from Jay delivery: started, steered, restarted, queued (position), interrupted, done, refused or dropped (reason, including queue full, lost access or stale run). If injection loses a race with task completion, show the actual queued result. A late stop never affects a successor. Processing outcomes refer to the sent message. Announce meaningful state transitions once for assistive technology.

Once the local outbox accepts a text message, the composer resets its choices. If delivery fails after that point, the message retains its original choices and run ID for retry. A failure before outbox acceptance leaves the draft and controls intact.

The Stop button uses the active progress action, whose button ID binds it to the displayed run. When there is no progress action, the sender can type `/stop` to target the known run. An A2A agent may publish its own `stop` skill, in which case the bridge reserves the progress action for runtime cancellation and routes the slash command to the skill. During the runtime kill timeout, the state describes the run as stopping. An immediate timeout report arrives as the bot's text reply, while the typed outcome is available when the run ends or detaches.

Keep existing slash commands, action buttons and form cards in the same conversation UI. Questionnaires keep their contract-permitted group behavior and responses stay directed to the bot; use the thread's context for the request where supported. Sensitive forms open only in the existing authenticated bot DM flow, with current secure entry, declined/expired/replaced/answered/failure states and platform-specific screen protection. Never surface answer values in search or the ask review, previews, chat context, notification bodies, outbox, diagnostics or screenshots used for acceptance. Existing restrictions on business conversations and form types apply.

## 6. Canvas and local search (R5)

Open the space canvas from the space header and the channel canvas from the channel header, including via a breadcrumb in the thread. The panel clearly identifies its scope and who can read/edit it. It is an encrypted shared document for goals, rules and notes; bots that have the corresponding access receive the applicable space and channel canvases as persistent context, including in threads. Show both sources in the channel canvas navigation and never expose restricted channel canvas content at space scope. When adding a bot or changing canvas audience, show who will gain access before saving. Keep external resource loading out of rendered canvas previews; links open only on explicit action.

```text
+----------------------------------+
| Canvas / Build               [x] |
| [Space notes] [Channel notes]    |
| Channel members can read        |
| Goals / Rules / Notes            |
|                      [Edit notes]|
+----------------------------------+
```

Canvas read view offers Edit where `canEdit` permits, including on companions. Show **No notes yet** when empty, Retry sync for missing keys, and an editor with Preview, Save, Cancel and an optional publish note. Show `encodedBytes` against the 240 KiB canonical content limit, the 192 KiB UTF-8 text limit and the summary limit (120 characters and 480 bytes). Explain `tooLong` before publish. Keep an authorized offline draft with **Draft on this device**. Show Saving, confirmed version and editor, or **Merged and saved** after a clean three-way merge. On conflict show both versions and reconcile against the current revision. Explain `notAllowed`, `offline`, `missingKey` and `rekeyPending` with the appropriate recovery state. Allow Clear and local version history (last 10) with Restore as a new authorized publish. On close offer Keep draft, Discard or Keep editing. On access loss clear text, drafts and local canvas versions for that scope. Use `canvas1` and the bot's context limit to explain capability and truncation (first part up to the configured per-canvas limit, default 8000 characters). Capability conveys no sync timestamp or version.

```text
+------------------------------------------------------+
| Search on this device                         [Close]|
| [from:@pat in:#build after:2026-12-01 "release"     ] |
| [From] [In] [Before] [After] [Has]     [Ask a bot]    |
| Studio / Build / Release checklist                   |
| Pat   Dec 8   ...release checklist...               |
+------------------------------------------------------+
+------------------------------------------------------+
| Ask Build bot                                        |
| Which checks are still open?                         |
| Build: 4 excerpts                                    |
| [x] Pat: The release checklist still needs QA.       |
| [Review disclosure]                 [Send question]  |
+------------------------------------------------------+
```

- Search local readable history, including retained read-only conversations. Search opened inside a chat or exact thread carries an editable preset `SearchScope` chip outside the grammar. Results show sender, date, breadcrumb and highlighted excerpt, newest first. Show truncation and refinement guidance at the hit limit. Jump to the exact timeline and anchor; if missing, show **Message unavailable** and offer its readable container. Label offline cache coverage.
- Match all words and phrases with case and Latin diacritic folding. Repeat `from:` or `in:` with OR within each filter, and combine `has:` tests with AND. `from:` accepts `me`, name, handle and quoted display name, matching all resolved duplicates. Suggestions show distinguishing labels. `in:` accepts `#channel`, `@person`, quoted title, `space:"name"`, `home` and `thread` (any thread). Both date filters accept local `YYYY-MM-DD`, `today` and `yesterday`; `after:` also accepts `7d` and `30d`. `after:` is inclusive and `before:` exclusive. `has:` supports `link`, `image`, `video`, `audio`, `file`, `media`, `poll`, `form`, `thread`, `mention` and `button`. Unknown filter names are plain words. Unresolvable recognized filters produce empty results and inline hints from `problems`. Keep grammar tokens stable across locales.
- Business conversations appear only when named by `in:` or searched from within the chat. Search excludes deleted messages, sensitive form rows, form summary values, control rows and thread-event lines.
- Leading unquoted `ask:`, `ask:@bot` or **Ask a bot** opens a preview. Enter never sends it directly. Pick any bot contact, use the inline bot reference or set a default ask bot. Search candidates use the filters and OR across question words, newest first. Show actual excerpt lines, sender/time, source counts and boundaries, bytes, truncation and allowed exclusions. Show truncation at the epic F candidate limits (20 sources, 50 lines, 1000 characters per line and 16 KiB of UTF-8 excerpt text). Apply the final 8 KiB structured metadata and 24 KiB body limits. Include only messages from the bot's current membership interval by default. Sources from before the bot joined, where the bot is absent or where another person is in a DM start off. Any inclusion outside the default requires enabling the named source with its boundary explicitly. Allow removal of individual lines.
- Always confirm nonempty disclosure, showing the exact lines, destination DM, the bot's declared processing and retention (or unknown), and that the excerpt persists as a DM and reaches the bot's provider. Show exclusions including business chats, sensitive data, deleted messages, lost memberships and media bytes. Attach no canvas. Recheck the confirmed selection at send and drop newly excluded lines without adding any. Show exclusions and report send failure with Retry without duplicate sends. The bot applies its chat scope on receipt. Offline preparation requires fresh review on reconnect. Open the bot DM containing the sent question and resulting reply. The turn is read-only with no tools.

S20 uses a scrollable canvas route with space and channel tabs. The native Markdown preview supports
headings, list markers, quotations, fenced and inline code, emphasis and explicit HTTP(S) links. It treats
HTML as literal text and displays inline image labels as plain text. The persisted draft contains the Markdown
body; the optional publish note stays in the editor until the publish or close. Clear and restore load
replacement text into the editor and use the same authorized save and conflict path as any change.
Search groups each timeline once, with the most recent matching timeline first and newest messages first
within it.

Ask review uses the existing group roster endpoint to recheck the user's read access to selected group
sources before handing the confirmed message to the DM outbox. If the connection drops before handoff,
the user prepares a new review. Delivery retries after handoff use the same message in the bot DM.

## 7. Agent parity and notification privacy (R6)

Use the method matrix in [agent API section 3.1](arch-agent-api.md#31-parity-floor-and-exclusions) as the parity floor for API, CLI and MCP. Management is off by default (`AGENT_ALLOW`); integrations enable an explicit test profile. The app reflects synchronized changes with the actor's bot badge and identity. The contract governs operator-only methods, model run scope, tool exposure and confirmation.

| Action family | Equivalent result for an agent acting under its Jay identity |
| --- | --- |
| Space and channel lifecycle, membership, categories, invites, roles and group placement | Same access checks; changes appear in the roster/list and honor initial channel provisioning. Invite join by a bot needs `allowBots`. |
| Thread create/list/rename/archive/reopen, read state and notification settings | Same root and scoping rules, including reopening on reply. |
| Topic/canvas, messages, one-send run options, files, reactions, pins and polls | Same actor attribution and encryption. Per-message run options follow the `messages.send` contract. |
| Contact and identity display name, standalone group create/member list/leave, mute, bot forms | Use the supported methods; bot forms are sent by bots and responses arrive as events. |
| Search and ask | Query the acting identity's local readable history. Headless ask uses only eligible bot-member sources because the API has no interactive disclosure preview. |

V1 parity excludes calls, device linking, account registration and administration, backup, MFA, business administration, moderation, blocking, reporting and delegation management. Public one-way channel parity is limited to the existing `postToChannel`.

Today the API's push service looks up a Jay device ID and provider token together. Pushes have generic localized text but may include routing/collapse identifiers. Keep OS permission help, test delivery and call settings. Report **Registered through the private push gateway** after successful sealed registration for this device and route. Show standard delivery when using the legacy route, such as a missing gateway key. Unsupported or disabled delivery explains that in-app unread still works. On mixed registrations, report each relevant route accurately, including VoIP independently.

Explain that the gateway sees the push token, locale and kind but receives no Jay device, conversation or actor ID. The provider sees token, timing, kind and locale class, and opaque collapse values. The gateway can link repeated activity for a token. ZCLOUD runs both services with separate credentials, data and logs; access to both sides can correlate identity and token. Keep locked copy generic. After sync and unlock, resolve to the permitted local destination or fall back to Home and a generic unavailable state. Check call ring and cancel on mixed installations independently.

S30 queues taps until the session unlocks. Mobile launch taps are read independently of push
registration. When there is no web tab, the worker marks the launch URL so the router can queue it
through the same unlock gate. The marker is app navigation data only. For a conversation that has
not arrived locally yet, the router gives inbox sync five seconds to store it. An unreadable or
unavailable target opens Home with generic unavailable text. Space channels use the current
membership view, and an unavailable local thread opens the parent conversation with its thread
directory. An incoming-call alert opens the caller's conversation when available. Live call handling
uses the existing pending-offer and call overlay path. The system ring uses the generic caller copy
described in the S29 reception notes, including when the key is unreadable. There is no wire or
database change.

## 8. Shared screen states and migration

These states apply also to dialogs, sheets and side panels. Errors stay where the action occurred so switching layouts never hides the recovery action.

| Surface | Empty and loading | Error / permissions | Offline / unsupported |
| --- | --- | --- | --- |
| Home / Updates | Keep existing empty and loading states; open the normal compose or browse action | Keep cached rows on refresh error and expose Retry | Existing history or public cache follows current behavior, including legacy routes |
| Spaces / channel list / categories | Directory offers Create/Join; skeleton while fetching; truthful empty category or repair action if membership lacks any usable channel | Missing keys show placeholder names and Retry sync. Private management rows stay visible as described in section 3 | Show authorized cached rows and last sync status. Hide Spaces when `GET /spaces` returns the unsupported 404; Home, Updates and eligible standalone threads stay available |
| Join, create, settings, members/invites | No eligible members/invites explains scope; in-progress actions disable duplicate submissions | Group all unusable invites under one copy. Show capacity, membership and sync states with their own next actions | Browse authorized cache; keep ordinary edit drafts, require online authorization for membership, invites, role and access mutations |
| Channel / thread / thread list | Empty timeline invites first message; empty thread list points to message actions; distinguish archived from no replies | Preserve scroll on transient failure; archived channel is read-only; replying reopens archived threads; missing roots get a tombstone; former members see read-only local history | Queued send is labeled only where reliable outbox applies. Otherwise retain draft and Retry; use `threads1` for bot reply location guidance |
| Bot profile / grants / composer | No grants, no model options, roster/profile loading and no activity state | Show unavailable capabilities, expired grants, rejected updates and unsupported scope with recovery | Show last applied grants and last reported isolation with timestamps; no offline claim of activation or revocation; legacy bot can still use its supported messaging |
| Canvas / search / ask | Blank canvas, no query, no matches and searching visibly distinct | Show key, conflict, filter and disclosure errors inline; permission removes inaccessible content | Authorized canvas/cache and local search work; no claim that cache is complete; ask and shared revisions wait for online validation |
| Deep links / notifications / restore | Defer destination until auth, keys, migration and access are ready | Generic unavailable after revoked/expired link; retry transient failures with preserved target | Navigate to accessible cached target only; fall back to inbox on incompatible app paths with an upgrade hint where supported |

On first launch after upgrade select Home, or honor a pending external intent. Upgrade local navigation in place, preserving IDs, group names/topics, contacts and bot identities, message anchors, unread/mutes and existing user settings. Never recreate/re-enroll a bot to migrate a row. A migration failure shows **Couldn't finish updating your chats** with Retry and recovery/help from Home if readable. Persist progress and resume idempotently; keep pre-upgrade data until successful. Restoring from a backup or linking a device can show partial local history with **Syncing** and Retry; absence of local keys/history is distinct from absence of membership. Keep Bots reachable and preserve existing bot badges in Home and standalone group details. On a successful upgrade, show a dismissible pointer to Spaces once.

The supported legacy floor is Jay 1.0.0 build 10. Legacy apps retain standalone chat/group and Updates routes. Advertise capability requirements before invites or commands that only work in new clients. Where the thread codec deliberately supplies a legacy-compatible text/quote envelope, old apps show it in the parent chat and new apps place it in the thread. Gate features when safe fallback cannot preserve audience or delivery. New clients connecting to an older server or bot keep ordinary chat flows and explain unsupported actions without pretending a grant, canvas update or model override worked. No plaintext fallback for encrypted metadata. The epic contracts include database migrations. Ops must back up the database before release. This UI document specifies the recovery states for the client and adds no migration.

### S11 implementation with the S09 controller boundary

- S11 uses `/spaces/:spaceId/channels/:groupId` for space chats and keeps `/chats/:id`
  for direct and standalone chats. Linked devices use the same invite and management screens. Channel details use the main pane
  with the channel list alongside at wide widths. The extra panel slot is reserved for
  later thread and canvas packages.
- On web, an incoming `/join/<id>#<secret>` is replaced in the current history entry with
  the application's secret-free hash route. The pending invite is held in memory through
  onboarding. A reload of the sanitized route requires the original link again.
- The migration gate opens the existing store through the S07 typed opener. A
  `MigrationFailure` takes over startup before chat services start. Retry reopens the same
  store. Copy diagnostic exports only the four fields in `toDiagnosticJson()`. This package
  adds no database migration.
- S09 exposes neither A13 placement nor membership edits for an existing channel
  (architecture section 8). Group placement, its role preview and count-specific refusal
  screens, and adding or removing a bot in an existing channel wait for controller support.
  S11 can add bots to the space roster and choose bots independently at channel creation.
  Channel topic editing also has no S09 action. The existing encrypted topic is displayed in
  the channel chat header.
- Category placement uses the separate category and order editor after a channel is created.
  After an uncertain create response, Retry sync resumes S09's durable operation without
  issuing a second create. The outbox exposes no pending destination ID to S11, so the user
  returns to the list after sync. Key rotation and stale invite re-wrapping run in the
  existing controller sync path.
- S11 does not persist a first-upgrade tour marker. Home starts with the Spaces tab or rail
  entry once the server supports Spaces.

### Thread navigation and notifications (S12)

- The parent conversation route carries the selected thread as `?thread=<rootId>`. The
  directory uses `?threads=1`. The chat and thread share the existing message renderer but use
  separate timeline scopes and draft keys. When there is room for both timelines, the thread
  uses the secondary pane. On phones and tablets it replaces the chat area.
- An app-generated local notification keeps the existing group notification type and adds
  `threadRoot` to its local-only tap data. Local notifications collapse by conversation and
  thread root. An unresolved local tap keeps the conversation open and offers its Threads list.
  A generic offline push contains only the conversation target. Jay opens that conversation
  and displays thread unread indicators when sync decrypts the replies. This release does not
  infer an exact destination from a generic push.
- The thread view marks read when the newest timeline items are displayed in a foreground,
  unlocked view. Mark as read in the thread menu is available when browsing older items.
  This package adds no wire metadata or database migration.

## 9. Component reuse

Paths below are relative to `src/client/calltype/lib`.

| Component | Reuse or change |
| --- | --- |
| Adaptive app shell and destinations | Extend `app/router.dart` with logical space/channel/thread targets and use an adaptive shell around existing routes. Extend `shared/widgets/main_navigation_bar.dart` for the phone root and reuse its badge logic in the new rail. |
| Inbox and space/channel lists | Keep `ChatListScreen` and its controller for standalone chats. Extract reusable conversation row presentation for channel rows if semantics match. New space picker, category tree, membership/invite views and permission-aware empty/loading states. Reuse shared `Avatar` and `BotBadge`. |
| Channel and thread timelines | Reuse `ChatScreen` content, `ChatMessageList`/ `JumpRequest`, `MessageBubble`/ `MessageAction` and existing quote/reaction/pin/media/form presentation. Give each timeline its own selection and draft state. Add a root affordance and Threads panel. |
| Composer and bot activities | Extend `MessageInput`, existing mention and slash-command pickers; add recipient-scoped options and run status. Reuse `NewBotScreen`, `BotsScreen` and existing bot links; add profile capability and delegation views. |
| Roles, names, mute and canvas | Reuse patterns from `GroupInfoScreen`, `GroupTopicField`, `GroupHeaderTitle`, group create and `mute_dialog.dart`. Add separate shared canvas editor/revision display and scope picker. |
| Search and ask | Extend `SearchScreen` and local `searchMessages` behavior in `message_search.dart` (current case/diacritic folding, newest-first scanning and limit indication). Add filter parser/chips, result breadcrumbs and ask review. Reuse message anchors. |
| Forms and notification settings | Reuse `FormCard`, `FormScreen`, `FormSummaryContent` and secure-screen lifecycle, plus `NotificationsScreen`, `NotificationPermissionBanner` and generic notification rendering; add scoped preferences and registration route state. |

## 10. Visual design, accessibility and localization

Use Jay's Material 3 `AppTheme` with petrol seed `#003840` and tertiary orange `#FF8545` in light/dark. Use theme surface/on-surface roles for nav, panes and dividers and tonal selection with text/icons. Use accent as emphasis only with measured contrast. Space rail uses initials/icons plus tooltip and full accessible name. Selected, unread, task and permission states combine text, shape or icon and semantics, so color never carries the distinction alone. Ensure at least 48 logical pixels for interactive targets, text contrast of 4.5:1 for normal text and 3:1 for large text and meaningful controls, and support 200% text scaling without clipping or inaccessible actions. Use overflow menus and scroll where needed.

Keyboard and switch users reach rail/list, header, timeline actions and composer in predictable order. Tab moves between regions, arrows move within a rail or list, Enter selects, and the context menu key exposes message actions alongside touch long press and mouse right click. Keep visible focus; opening a panel focuses its heading or first meaningful control; closing returns focus to the invoker or nearest surviving row. Esc closes the topmost transient surface first. Ctrl/Command+K opens Search when the app has focus, with explicit button fallback where browser/OS captures it. Standard editing shortcuts remain available. Expose semantic labels for private channels, bot identity, role, selected/current item, expanded categories, unread count and thread reaction/actions. Use polite announcements for result counts and run state, actionable errors for failed saves, and no secret values in semantics. Honor reduced motion.

Localize new UI strings in all 19 existing ARB files. Use named ICU placeholders/plural forms, localized timestamps and counts, directional placement for RTL, and wrap long labels. Preserve user-supplied names and command tokens. English and Czech examples below; the rest of the spec defines copy coverage. Localize every visible state, including typed invitation, capacity, delegation rejection, steering, canvas and search feedback, and both registration paths. Add locale tests for Czech plural forms, RTL focus order and long translations. Use existing strings for common actions when meaning matches.

| Key | English | Czech |
| --- | --- | --- |
| navSpaces | Spaces | Prostory |
| spaceCreate / spaceJoin | Create space / Join space | Vytvořit prostor / Připojit se k prostoru |
| spaceChannel | Space channel | Kanál prostoru |
| spaceVisibilityOpen / spaceVisibilitySelected | Open to people in this space / Selected members | Pro všechny lidi v prostoru / Vybraní členové |
| spaceNamesSyncing | Names are syncing | Synchronizují se názvy |
| spaceInviteInvalid | This invite is no longer valid. | Tato pozvánka už není platná. |
| spaceLateJoin | Messages from before you joined are not available. | Zprávy z doby před vaším připojením nejsou dostupné. |
| spaceChannelArchived | This channel is archived. | Tento kanál je archivovaný. |
| spaceDeviceLimit | Too many devices in this channel. | V tomto kanálu je příliš mnoho zařízení. |
| spaceNoLongerMember | You are no longer a member. | Už nejste členem. |
| spaceBots | Bots | Boti |
| threadStart / threadList | Start thread / Threads | Založit vlákno / Vlákna |
| threadArchive / threadReopen | Archive thread / Reopen thread | Archivovat vlákno / Znovu otevřít vlákno |
| threadReplyCount | {count, plural, one {1 reply} other {{count} replies}} | {count, plural, one {1 odpověď} few {{count} odpovědi} other {{count} odpovědí}} |
| threadUntitled | Thread | Vlákno |
| threadNotifyDefault / threadNotifyAll / threadNotifyNone | Participation / All replies / Muted | Při účasti / Všechny odpovědi / Ztlumeno |
| threadReplyReopens | Replying reopens this thread. | Odpovědí se toto vlákno znovu otevře. |
| canvasTitle / canvasDraft | Canvas / Draft on this device | Sdílené poznámky / Koncept v tomto zařízení |
| canvasConflict | Someone saved a newer version. Review both versions. | Někdo uložil novější verzi. Zkontrolujte obě verze. |
| searchLocal / searchAsk | Search on this device / Ask a bot | Hledat v tomto zařízení / Zeptat se bota |
| searchAskReview | Review excerpts | Zkontrolovat úryvky |
| botDelegation / botRevoke | Delegation / Revoke access | Delegovaná oprávnění / Odebrat přístup |
| botRevokePending | Revocation pending | Čeká se na odebrání přístupu |
| botLegacyAccess | Legacy access | Přístup podle původního nastavení |
| botIsolationUnknown | Isolation status unavailable | Stav izolace není k dispozici |
| botModelOneMessage | For this message only | Pouze pro tuto zprávu |
| botWorking / botSendUpdate | Working / Send update | Pracuje / Poslat doplnění |
| botQueue / botQueued | Queue for next turn / Queued for next turn | Zařadit na další zpracování / Zařazeno na další zpracování |
| botSteered | Sent to running task | Odesláno do probíhající úlohy |
| botRunStatusUnavailable | Bot status unavailable | Stav bota není k dispozici |
| botIsolationVerified | Isolation verified | Izolace ověřena |
| botModelChoiceIgnored | Model choice ignored: {reason} | Volba modelu nebyla použita: {reason} |
| messageUnavailable | Message unavailable | Zpráva není dostupná |
| offlineCached | Offline. Showing saved content. | Jste offline. Zobrazuje se uložený obsah. |
| targetUnavailable | This conversation is unavailable. | Tato konverzace není dostupná. |
| featureUpdateRequired | Update Jay to use this feature. | Pro použití této funkce aktualizujte Jay. |
| chatsUpgradeIncomplete | Couldn't finish updating your chats. | Aktualizaci chatů se nepodařilo dokončit. |

## 11. UI acceptance criteria

Use deterministic fixtures with people, bots, duplicate names, private channels, active/archived threads, pending keys and legacy capabilities. Check current light and dark styling at 390, 840 and 1440 logical px, plus 200% text scale. Build widget tests for state transitions and main screenshots. Exercise integrated flows with FakeMultiDeviceServer, real server via SharedContainers, bot bridge tests and Linux/web Flutter integration where reachable.

| ID | Observable pass condition | Verification |
| --- | --- | --- |
| UI-AC1 | Fresh upgrade opens Home with the same direct, bot and standalone group rows, unread/mute state and working legacy links; Updates remains separate. | Upgrade fixture/widget |
| UI-AC2 | Space selection opens a channel list and responsive layouts show the specified pane count. Resize and browser back/forward preserve thread draft, root anchor, focus recovery and main chat route. | Widget, screenshots, web navigation |
| UI-AC3 | Invited person can complete onboarding, joins once and opens the default channel with real names, even with no other device online. A separate missing-key fixture keeps channels usable with placeholders. Retry leaves no duplicate membership. Private channel rows follow membership and management permissions. | Widget and multi-device/server integration |
| UI-AC4 | Upgrading or restoring preserves bot identity IDs and associations. Forced migration failure shows recoverable error; Retry restores all prior bot rows with no re-registration. | Migration fixture, widget |
| UI-AC5 | Two authorized members across phone/web see the same offline and online bots in roster and eligible mention searches. A bot added by an agent appears for both; outsiders cannot see restricted bot membership. | Widget and multi-device integration |
| UI-AC6 | Root menu creates one named thread. Reply shows only in capable clients' thread timelines, increments once, and links search hits to the exact reply. An authorized reply reopens an archived thread for every device. A reply is disabled when the channel itself is archived. | Widget, legacy fixture and bot integration |
| UI-AC7 | Channel open and thread directory open leave thread unread intact. Focused read clears only that thread; aggregate badges avoid double count. All three local modes obey the notification table, including generic offline pushes to muted participants and no offline push to non-participants on All replies. | Widget and notification integration |
| UI-AC8 | Owner can review, sign and revoke a narrow grant. Failed signing keeps the draft. Partial and delivery-pending statuses are distinct. A rejection explains the reason and keeps the previous list in force. Revocation keeps the bot ID and shows remaining policy access where applicable. | Widget and bridge integration |
| UI-AC9 | Only an authenticated owner-state report renders isolation mode. A cached report shows its probe time and last-reported status when the bridge is offline. Unisolated and no-local-process states are distinct. No diagnostics expose secret material or filesystem paths. | Widget, bridge integration fixtures for Linux/macOS/Windows |
| UI-AC10 | An advertised model/effort override applies to one send and one target. Failed send retains it, accepted send resets it, stale options require explicit recovery. Run-state fixtures show steered, restarted, queued, interrupted, refused and dropped outcomes after send, with reactions off. Test stop outcomes, stale run IDs, ignored choices and the legacy fallback. | Widget and provider fixtures |
| UI-AC11 | Authorized editors save canvas, read-only user cannot edit, clean merges save, conflicts retain drafts, size errors precede sealing, restore creates a new revision and revocation clears cached notes. Bot context refreshes on version or provider-session change, remains scoped and enforces truncation. | Widget, multi-device and bridge integration |
| UI-AC12 | Filters combine case/diacritic-insensitive text with scope, sender, dates and attachment kind. Offline cached matches open exact anchors; unknown filters are words, unresolved known values show hints with empty results, duplicate names match all, business search requires explicit scope and an exact thread preset opens the correct reply. | Parser units and widget |
| UI-AC13 | Running local search or pressing Enter on `ask:` sends nothing. Review shows actual lines, source boundaries, destination and retention. Pre-membership and non-member sources start off and require explicit opt-in. Deleted rows or revoked sources drop at send. Business, sensitive form data and canvas never appear in the DM excerpt. | Widget and multi-device integration |
| UI-AC14 | With an explicit test `AGENT_ALLOW` profile, an actor using CLI/MCP creates channel and thread, invites, updates canvas, sends and reacts; app renders the same canonical state, bot actor and effective permissions as for UI actions. | Agent/client integration |
| UI-AC15 | Sample pushes and gateway traces meet the identity/token separation gate, show generic locked-screen copy, and resolve or fall back safely after sync/unlock. Settings distinguish sealed registration, legacy registration and no delivery, and explain correlation by an operator with access to both services. | Integration and widget |
| UI-AC16 | Screen reader and keyboard can traverse all destinations, handle errors, send a thread reply, and return focus. Selected, unread and archive states remain understandable in monochrome and at large text scale. | Semantics/widget and screenshots |
| UI-AC17 | Legacy app, server and bot fixtures preserve ordinary chats while unsupported features are gated. Sensitive form cards work in eligible DMs and value-free states stay out of search, canvas, push and ask. | Widget, compatibility and form integration |
| UI-AC18 | Missing keys, offline cached views, role loss and retries render their own states on phone and wide layouts; revocation retains read-only history and clears canvas, keys and drafts. Switching destinations keeps locked content hidden. All new message keys exist in 19 ARBs. | Widget, golden fixtures and localization check |
| UI-AC19 | A linked device can join and manage by role. 1.5.0: it shows delegations read only, and the link and removal dialogs carry no bot access warning. From 1.6.0 (C2): it signs delegations once the owner key arrives, and the link and removal dialogs explain bot access and the need to reset bot ownership after theft. | Widget and multi-device/server integration |
| UI-AC20 | Invite rows distinguish missing secret, stale, and usable links; malformed links differ from the generic unusable state. Open-channel bot membership is separate, and private non-member management rows never expose the channel name or chat. | Widget and multi-device/server integration |

## Review log

Fable's review items are numbered as in `review-ui-by-fable.md`. Accepted findings follow the final epic contracts where the suggested remedy predates them.

| # | Verdict | Reason |
| --- | --- | --- |
| 1 | Accepted | Since 1.5.0, joining and management are available on every linked device according to identity and role (Q3). |
| 2 | Accepted | Authenticated owner state now supplies the last isolation report; fail-closed diagnostics stay on the host. |
| 3 | Accepted | Run outcomes arrive after send, and typed state works with acknowledgment reactions disabled. |
| 4 | Accepted | Q11 allows any bot contact with default-off sources and explicit boundary-based disclosure. |
| 5 | Accepted | Revocation keeps read-only history and last-known titles and clears keys, canvas and drafts. |
| 6 | Accepted | A private non-member management row uses a locked placeholder and permitted actions. |
| 7 | Accepted | Invites are space-wide, the final grant can supply the inviter and join opens the default channel. |
| 8 | Accepted | Unusable invites share one error, with separate malformed-link, admission and throttle states. |
| 9 | Accepted | Invite controls reflect defaults, limits, QR support, key freshness and this device's link secret. |
| 10 | Accepted | Space settings and channel lifecycle now expose the contract actions and default-channel constraints. |
| 11 | Accepted | Capacity feedback covers member, channel, space, invite and device limits. |
| 12 | Accepted | Open channels derive human membership and list explicitly added bots separately. |
| 13 | Accepted | Membership actions follow open-channel derivation, bot role rules and mandatory ownership transfer. |
| 14 | Accepted | Missing-key placeholders allow member messaging, and successful link join supplies the current key. |
| 15 | Accepted | Membership boundaries explain the lack of earlier messages at join and audience changes. |
| 16 | Accepted | D25 puts the canonical name in the channel state written by its creator. |
| 17 | Accepted | Three notify modes and automatic participation match the local and offline delivery limits. |
| 18 | Accepted | An authorized reply reopens an archived thread. |
| 19 | Accepted | The final `threads1` capability predicts reply location and bot threads address the bot automatically. |
| 20 | Accepted | Status follows list versions and per-device application; revoked grants leave the applied list after confirmation. |
| 21 | Accepted | Grants support identity, space and group targets, with optional model limits and labels. |
| 22 | Accepted | A foreign bot can report the recipient's current rights via run-state `you`. |
| 23 | Accepted | Bot-side model rejections surface on the reply; stale advertised options are checked before send. |
| 24 | Accepted | Busy state exposes queue depth, interrupt, stop controls and typed results. |
| 25 | Accepted | Canvas states cover clean merge, notes, history, clearing, role checks and final byte budgets. |
| 26 | Accepted | Search follows the final grammar and uses a separate exact-thread preset. |
| 27 | Accepted | Business chat search requires explicit scope, and ask always excludes business content. |
| 28 | Accepted | Final ask previews carry actual lines and source choices, with no canvas in the DM. |
| 29 | Accepted | The final parity matrix includes thread preferences and run options and excludes delegation management. |
| 30 | Accepted | Registration copy follows the observable route and states the limits of shared operation. |
| 31 | Accepted | Home and the contract role names are used consistently. |
| 32 | Accepted | Placement preserves audience and handles absent and non-primary members explicitly. |
| 33 | Accepted | An old server hides Spaces while standalone threads remain available. |
| 34 | Accepted | The thread UI handles unnamed and provisional roots, event lines, nesting and business exclusion. |
| 35 | Accepted | Read actions are scoped to a conversation or thread. |
| 36 | Accepted | The rekey state explains paused writes and gives eligible rotators recovery guidance. |
| 37 | Accepted | Space order is manual and stored locally and in backup. |
| 38 | Accepted | Run options are public and unsigned, with a shared effort list per bot. |
| 39 | Accepted | An old runtime without a state reply offers no delegation controls. |
| 40 | Accepted | `canvas1` indicates support, with no claim about a bot's current revision. |
| 41 | Accepted | Phone root headers provide Search and a More menu for Contacts and Settings. |
| 42 | Accepted | Copy examples and 19-ARB coverage now include the reviewed states. |
| 43 | Accepted | The final README already lists R1 through R6, which matches this UI contract. |

## References

- Buzz inspiration and regression examples, local owner handoff at `/home/zahy/handoff/Jay/2026-12-09-analyza-buzz-xyz.md`; prior thread/folder analysis in section 1 of `/home/zahy/handoff/Jay/2026-12-08-vlakna-formulare.md`.
- [Agent messaging design](../2026-11-05-agent-messaging-design.md) and [agent messaging contract](../2026-11-05-agent-messaging-contract.md).
- [Group topics](../2026-11-13-group-topics.md), [bot forms](../2026-12-08-bot-forms.md) and [public bot DMs](../2026-11-27-bot-public-dm.md).
- [Notifications](../2026-11-06-notifications.md) and [call ringing](../2026-11-06-call-ringing.md).

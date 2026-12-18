// ---------------------------------------------------------------------------
// Device.cs — Represents a single client device (phone, desktop, etc.)
// ---------------------------------------------------------------------------
// Each device has its own X3DH key bundle (identity key + signed pre-key)
// so the server can broker key exchanges without ever seeing plaintext.
// UserHandle is a short, human-readable alias (e.g. "CT-ABCD-EF23") that
// clients use to discover each other; it is unique across the system.
// ---------------------------------------------------------------------------

namespace CallType.Api.Models;

public class Device
{
    public Guid DeviceId { get; set; }

    /// <summary>
    /// Short, human-readable device alias in format "CT-XXXX-XXXX" (12 chars).
    /// Unique across the system — used for device discovery during key exchange.
    /// </summary>
    public string UserHandle { get; set; } = string.Empty;

    /// <summary>
    /// Optional display name the device owner chose to show contacts who add
    /// them (e.g. via QR/handle). Same trust level as UserHandle: plaintext,
    /// server-visible discovery metadata, never message content. Null means
    /// "show the handle" — an anonymous device is never forced to pick one.
    /// </summary>
    public string? DisplayName { get; set; }

    /// <summary>
    /// X3DH long-term identity public key. Clients verify this never changes
    /// for a given device to detect MITM attacks.
    /// </summary>
    public byte[] IdentityKey { get; set; } = [];

    /// <summary>
    /// X3DH signed pre-key — rotated periodically by the client.
    /// The server stores the latest version so new contacts can initiate sessions.
    /// </summary>
    public byte[] SignedPreKey { get; set; } = [];

    public byte[]? SigningKey { get; set; }
    public byte[]? Signature { get; set; }

    /// <summary>
    /// Platform-specific push notification token (APNs / FCM).
    /// Null when the device has not registered for push or has revoked it.
    /// </summary>
    public string? PushToken { get; set; }

    /// <summary>
    /// Push platform identifier ("fcm", "apns" or "webpush"). Null when PushToken is null.
    /// Max 10 chars — kept short because the set of platforms is small and fixed.
    /// </summary>
    public string? PushPlatform { get; set; }

    /// <summary>
    /// BCP-47 locale the app registered with its push token (e.g. "cs",
    /// "en-US"), max 16. Server pushes are generic texts the SERVER renders
    /// (the app is not running to localize them), so it needs the language.
    /// Null = English. Cleared together with the token.
    /// </summary>
    public string? PushLocale { get; set; }

    /// <summary>
    /// iOS PushKit (VoIP) token, lowercase hex, max 200. Separate from
    /// <see cref="PushToken"/> because iOS hands out a different token for
    /// VoIP pushes and the alert token keeps serving messages. A device with
    /// this token can ring (CallKit) while the app is closed; spec
    /// 2026-11-06-call-ringing R2. Cleared by DELETE voip-token, by DELETE
    /// push-token (logout) and when APNs reports it dead.
    /// </summary>
    public string? VoipPushToken { get; set; }

    /// <summary>
    /// The Android app declared (push-token registration, <c>ringCalls</c>)
    /// that it handles data-only ring pushes with a full-screen call
    /// notification. Explicit opt-in because an older app would silently
    /// drop a data-only push and the call would neither ring nor show
    /// "Incoming call". Only ever true for platform "fcm".
    /// </summary>
    public bool PushRingCalls { get; set; }

    /// <summary>
    /// True once member rows of ordinary groups this device held as an
    /// identity of its own moved to an identity it was linked to
    /// (DeviceListEndpoints.MoveGroupRowsToIdentityAsync, or the 1.5.0 data
    /// migration). Never cleared: peers of those groups may know the device
    /// as a standalone contact for as long as they keep it.
    ///
    /// WHY next to <see cref="DeviceListMember.FormerIdentity"/> (review 16
    /// of 1.5.0): that mark is gone with the list row at unlink, and at the
    /// next link there are no rows left to move, so nothing set it again.
    /// The apps before 1.5.0 that have the device as a contact still refuse
    /// the list naming it, and their sends to the group failed for good.
    /// Every new list row of the device copies this value.
    /// </summary>
    public bool FormerIdentity { get; set; }

    // -----------------------------------------------------------------
    // Private push (arch-private-push.md section 4). Each channel (alert =
    // PushToken, VoIP) is EITHER legacy (raw token) OR sealed, never both;
    // the registration endpoints replace the other form in the same UPDATE.
    // -----------------------------------------------------------------

    /// <summary>
    /// 32-byte key the device generated for the encrypted push data "d" and
    /// the per-device collapse value. Set while at least one channel is
    /// sealed (both registrations send the same key, the last one wins);
    /// null when neither is. Server-visible: lets this server encrypt routing
    /// data, reveals nothing about the device token.
    /// </summary>
    public byte[]? PushKey { get; set; }

    /// <summary>
    /// Provider class of a SEALED alert registration ("fcm", "apns",
    /// "webpush"), needed to route rings (only "fcm" rings through the alert
    /// channel). Null for legacy registrations, where PushPlatform says it.
    /// </summary>
    public string? PushProviderClass { get; set; }

    /// <summary>Key id (16 hex) of the gateway key the alert token was sealed to; null when not sealed.</summary>
    public string? PushGatewayKeyId { get; set; }

    /// <summary>
    /// The APNs VoIP token sealed to the gateway (base64url, max 1024). Set
    /// instead of <see cref="VoipPushToken"/>, never next to it.
    /// </summary>
    public string? VoipPushSealed { get; set; }

    /// <summary>Key id of the gateway key the VoIP token was sealed to; null when not sealed.</summary>
    public string? VoipGatewayKeyId { get; set; }

    /// <summary>
    /// SHA-256 hash of the device secret issued at registration time.
    /// The raw secret is returned once to the client and never stored.
    /// Authentication works by hashing the client-provided secret and
    /// comparing it to this value — same pattern as API key auth.
    /// </summary>
    public byte[] DeviceSecretHash { get; set; } = null!;

    /// <summary>
    /// True when the device declared itself an automated bot at registration.
    /// Self-declaration, not verification — it only drives the "BOT" badge in
    /// clients. Immutable: set once in POST /devices, no endpoint updates it.
    /// For queueing, TTL, rate limits and push a bot is an ordinary device.
    /// </summary>
    public bool IsBot { get; set; }

    /// <summary>
    /// The bot's published command list ("/help - Show help") as JSON
    /// (<c>[{"command","description"}]</c>), set only by the bot itself via
    /// PUT /devices/{id}/bot-commands. Public plaintext metadata like
    /// DisplayName, never message content. Stored as one text column rather
    /// than a child table because it is always read and replaced as a whole
    /// and is small (max 50 entries). Null means "no list published".
    /// </summary>
    public string? BotCommandsJson { get; set; }

    /// <summary>
    /// Inbound policy a bot published via PUT /devices/{id}/bot-policy (spec
    /// 2026-11-09-bot-access A1): null or "open" = anybody may message it
    /// (the default, so bots older than the policy keep working), "owners" =
    /// the hub stores 1:1 messages only from <see cref="BotInboundOwnerIds"/>
    /// and group messages only for groups with one of them as a member.
    /// WHY on the server at all: the bot drops strangers before decryption
    /// anyway, but only after the server stored and pushed every message,
    /// so a stranger could still fill the bot's queue.
    /// </summary>
    public string? BotInboundMode { get; set; }

    /// <summary>
    /// Owner IDENTITIES (primary device ids) of an "owners" policy, resolved
    /// from handles when the bot published it; companions of an owner count
    /// through their primary. Null when the mode is not "owners".
    /// </summary>
    public List<Guid>? BotInboundOwnerIds { get; set; }

    /// <summary>
    /// Spaces whose OPEN channels an "owners" policy admits group messages
    /// from (arch-delegation.md 6). A private channel of such a space is
    /// admitted only through <see cref="BotInboundGroupIds"/>. Null = none.
    /// </summary>
    public List<Guid>? BotInboundSpaceIds { get; set; }

    /// <summary>
    /// Spaces whose current members may send this bot 1:1 messages (a
    /// <c>space</c> grant with <c>direct</c>). Null = none.
    /// </summary>
    public List<Guid>? BotInboundDirectSpaceIds { get; set; }

    /// <summary>
    /// Groups (or channels) an "owners" policy admits group messages from
    /// regardless of who is in them. Null = none.
    /// </summary>
    public List<Guid>? BotInboundGroupIds { get; set; }

    /// <summary>
    /// Run options a bot advertised via PUT /devices/{id}/bot-run-options
    /// (arch-steering-model.md 2.2): model ids and labels, efforts, defaults,
    /// steer level, stop support and the operator's own data note
    /// (processing, retention) for the <c>ask:</c> disclosure. Public
    /// plaintext like <see cref="BotCommandsJson"/>, returned as the
    /// <c>run</c> field of GET /devices/{id}/bot-commands. Null = never
    /// published or cleared.
    /// </summary>
    public string? BotRunOptionsJson { get; set; }

    /// <summary>
    /// Capability tokens the device published (PUT /devices/{id}/capabilities,
    /// arch-spaces-channels.md A20), e.g. "spaces1". The FULL list is sent at
    /// every app start, so a downgraded app withdraws what it lost and
    /// senders stop addressing it with control messages it cannot handle
    /// (decision D5). Null = never published (old app). Server-visible: it
    /// roughly tells the app generation of a device (README metadata table).
    /// </summary>
    public List<string>? Capabilities { get; set; }

    public DateTimeOffset CreatedAt { get; set; }

    /// <summary>
    /// Updated on every authenticated API call from this device.
    /// Used for stale-device cleanup and rate-limiting heuristics.
    /// </summary>
    public DateTimeOffset LastSeenAt { get; set; }

    // Navigation properties
    public List<OneTimePreKey> OneTimePreKeys { get; set; } = [];
    public List<AccountDevice> AccountDevices { get; set; } = [];
    public List<GroupMember> GroupMemberships { get; set; } = [];
}

// ---------------------------------------------------------------------------
// PushNotificationService.cs - Push notification delivery for offline devices
// ---------------------------------------------------------------------------
// When a message is queued for an offline device (or a call offer finds the
// callee offline, or a channel posts), this service wakes the device through
// its registered provider: FCM (Android), APNs (iOS) or Web Push (browsers).
// The push is a VISIBLE but generic notification ("New message"): the server
// has no plaintext because of E2E encryption, and names would leak metadata
// to Apple/Google (spec 2026-11-06-notifications, N2).
//
// The provider senders (IPushSender) own HTTP and payload format; this
// service owns the device lookup, dispatch by Device.PushPlatform and
// clearing of tokens the provider declared dead.
//
// Private push (arch-private-push.md 4.2, 4.3): a device registered with
// PushPlatform "gateway" (alert) or VoipPushSealed (VoIP) holds only tokens
// sealed to the push gateway; those go through GatewayPushSender with the
// device's PushKey. Legacy devices keep the direct senders unchanged.
//
// Registered as a singleton: it holds the per-channel throttle and uses
// IServiceScopeFactory for short-lived DbContext scopes, avoiding the
// scoped-in-singleton anti-pattern.
// ---------------------------------------------------------------------------

using System.Collections.Concurrent;
using Microsoft.EntityFrameworkCore;
using CallType.Api.Data;

namespace CallType.Api.Services;

/// <summary>
/// "At most one push per channel per window" (channels plan §3). Split out of
/// <see cref="PushNotificationService"/> and given an explicit clock so the
/// rule can be unit tested without a database, FCM or real waiting.
/// </summary>
internal sealed class ChannelPushThrottle
{
    // ponytail: in-memory, per-process state. Correct only because the API runs
    // as exactly ONE App Service instance (CLAUDE.md design decision 6); a
    // restart merely allows one extra push. Move to a shared store (DB column /
    // Redis) together with the SignalR backplane if the API is ever scaled out.
    // Grows by one small entry per channel that ever posted, bounded by the
    // number of channels, so no eviction.
    private readonly ConcurrentDictionary<Guid, DateTimeOffset> _lastPush = new();

    /// <summary>True = the caller may push now (and the window restarts).</summary>
    public bool TryAcquire(Guid channelId, DateTimeOffset now, TimeSpan window)
    {
        // Compare-and-swap loop instead of a lock: two posts published at the
        // same moment must not BOTH see "window elapsed" and both push.
        while (true)
        {
            if (!_lastPush.TryGetValue(channelId, out var last))
            {
                if (_lastPush.TryAdd(channelId, now)) return true;
            }
            else
            {
                if (now - last < window) return false;
                if (_lastPush.TryUpdate(channelId, now, last)) return true;
            }
        }
    }
}

public class PushNotificationService
{
    /// <summary>Consecutive "rejected" answers for one stored sealed value that clear it (section 4.2).</summary>
    public const int RejectedLimit = 3;

    private readonly ChannelPushThrottle _channelThrottle = new();
    private readonly IServiceScopeFactory _scopeFactory;
    private readonly Dictionary<string, IPushSender> _senders;
    private readonly Dictionary<string, IRingPushSender> _ringSenders;
    private readonly GatewayPushSender? _gateway;
    private readonly ILogger<PushNotificationService> _logger;

    // ponytail: in-memory, per-process, like ChannelPushThrottle (one API
    // instance). Key = device + channel; value = hash of the stored sealed
    // value and its consecutive "rejected" count. A restart only delays the
    // clearing; any other answer for that value resets it. Bounded by the
    // number of sealed devices that are being rejected right now.
    private readonly ConcurrentDictionary<(Guid DeviceId, SealedChannel Channel), (string ValueHash, int Count)>
        _rejections = new();

    private long _skippedWhileDisabled;

    public PushNotificationService(
        IServiceScopeFactory scopeFactory,
        IEnumerable<IPushSender> senders,
        ILogger<PushNotificationService> logger)
        : this(scopeFactory, senders, null, logger)
    {
    }

    public PushNotificationService(
        IServiceScopeFactory scopeFactory,
        IEnumerable<IPushSender> senders,
        GatewayPushSender? gateway,
        ILogger<PushNotificationService> logger)
    {
        _scopeFactory = scopeFactory;
        _senders = senders.ToDictionary(s => s.Platform, StringComparer.Ordinal);
        // Ring capability is a second interface on the same singletons
        // (APNs VoIP, FCM data-only), so no extra DI registration is needed.
        _ringSenders = _senders.Values.OfType<IRingPushSender>()
            .ToDictionary(s => s.Platform, StringComparer.Ordinal);
        _gateway = gateway;
        _logger = logger;
    }

    private bool GatewayOn => _gateway is { IsConfigured: true };

    /// <summary>Which column of a device a sealed value came from.</summary>
    private enum SealedChannel { Alert, Voip }

    /// <summary>What one alert dispatch needs from the device row.</summary>
    private sealed record AlertTarget(Guid DeviceId, string Token, string? Platform, string? Locale, byte[]? PushKey,
        List<string>? Capabilities = null)
    {
        /// <summary>
        /// The app behind this device syncs chat messages in the background
        /// (spec 2026-12-19-background-sync). WHY a capability and not every
        /// iOS device: an app before 1.8.0 woken by content-available would
        /// reconnect its hub, show a local notification NEXT to the alert and
        /// leave a socket behind that hides the next push.
        /// </summary>
        public bool BackgroundSync => Capabilities?.Contains(BackgroundSyncCapability) == true;
    }

    /// <summary>Capability token of an app with background sync.</summary>
    public const string BackgroundSyncCapability = "bgsync1";

    /// <summary>
    /// Sends one push to a device if it has a registered push token.
    /// </summary>
    /// <remarks>
    /// Never throws: push delivery failures are logged and swallowed. Push is
    /// a best-effort optimization; the client still gets its messages on the
    /// next connect via the store-and-forward queue. Virtual so hub tests can
    /// record who would be woken without any provider.
    /// </remarks>
    public virtual async Task SendPushAsync(Guid recipientDeviceId, PushNotification notification)
    {
        try
        {
            using var scope = _scopeFactory.CreateScope();
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();

            var device = await db.Devices.AsNoTracking()
                .Where(d => d.DeviceId == recipientDeviceId && d.PushToken != null)
                .Select(d => new AlertTarget(d.DeviceId, d.PushToken!, d.PushPlatform, d.PushLocale, d.PushKey,
                    d.Capabilities))
                .FirstOrDefaultAsync();
            if (device is null) return;

            await DispatchAsync(db, device, notification);
        }
        catch (Exception ex)
        {
            _logger.LogWarning(ex, "Push to device {DeviceId} failed", recipientDeviceId);
        }
    }

    /// <summary>
    /// Wakes the offline followers of a channel after a new post: one generic
    /// "channel_post" push each (K04: no channel name, no text; the client
    /// pulls GET /channels/mine itself). Throttled per channel so a chatty
    /// channel cannot spam lock screens.
    /// </summary>
    /// <param name="isOnline">
    /// Supplied by the caller (the hub's connection map) so this service does
    /// not depend on the hub. Online followers already got the SignalR event.
    /// </param>
    public async Task SendChannelPostPushAsync(Guid channelId, TimeSpan throttleWindow, Func<Guid, bool> isOnline)
    {
        if (!_channelThrottle.TryAcquire(channelId, DateTimeOffset.UtcNow, throttleWindow)) return;

        try
        {
            using var scope = _scopeFactory.CreateScope();
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();

            // ONE joined query returning only what a send needs, for every
            // follower that can be pushed at all, not a device lookup per follower.
            var targets = await db.ChannelFollowers
                .Where(f => f.ChannelId == channelId)
                .Join(db.Devices.Where(d => d.PushToken != null),
                    f => f.DeviceId, d => d.DeviceId,
                    (f, d) => new AlertTarget(d.DeviceId, d.PushToken!, d.PushPlatform, d.PushLocale, d.PushKey))
                .ToListAsync();

            var notification = PushNotification.ForChannelPost(channelId);
            // ponytail: sequential sends on one DbContext. Fine for beta-sized
            // channels and it runs in the background; switch to FCM topics (one
            // call per post) before channels reach tens of thousands of followers.
            foreach (var target in targets)
                if (!isOnline(target.DeviceId))
                    await DispatchAsync(db, target, notification);
        }
        catch (Exception ex)
        {
            // The caller does not await this task (fire-and-forget), so an
            // escaping exception would go unobserved. Push stays best-effort.
            _logger.LogWarning(ex, "Channel post push for channel {ChannelId} failed", channelId);
        }
    }

    // -----------------------------------------------------------------------
    // Ringing (spec 2026-11-06-call-ringing, R2/R3/R6; arch-private-push 4.2)
    // -----------------------------------------------------------------------

    /// <summary>What a device registered for ringing, legacy and sealed.</summary>
    private sealed record RingRegistration(string? VoipPushToken, string? VoipPushSealed, string? PushToken,
        string? PushPlatform, string? PushProviderClass, bool PushRingCalls, string? PushLocale, byte[]? PushKey);

    /// <summary>
    /// One ring route: a direct provider (<see cref="Direct"/> set) or the
    /// gateway (<see cref="Sealed"/> set, from column <see cref="Channel"/>).
    /// </summary>
    private sealed record RingTarget(IRingPushSender? Direct, string Token, SealedChannel Channel, bool Sealed);

    /// <summary>
    /// Which route would ring this device, or null. Order of section 4.2:
    /// (1) sealed VoIP via the gateway, (2) legacy VoIP via APNs, (3) sealed
    /// FCM with ringCalls via the gateway, (4) legacy FCM with ringCalls. The
    /// first that applies AND whose sender is configured wins: a ring that
    /// cannot be sent must not tell the caller "ringing" and leave them
    /// waiting the whole ring time for nothing. <paramref name="voipAllowed"/> false (cancel)
    /// skips both VoIP routes: every VoIP push must be reported to CallKit as
    /// a NEW call. Gateway routes need a UUID call id (the only clear
    /// identifier the gateway accepts) when <paramref name="callId"/> is given.
    /// </summary>
    private RingTarget? RingRoute(RingRegistration? r, bool voipAllowed, string? callId)
    {
        if (r is null) return null;
        var gatewayUsable = GatewayOn && r.PushKey is { Length: PushData.KeyLength }
                            && (callId is null || GatewayPushSender.IsUuid(callId));
        if (voipAllowed && r.VoipPushSealed is not null && gatewayUsable)
            return new RingTarget(null, r.VoipPushSealed, SealedChannel.Voip, Sealed: true);
        if (voipAllowed && r.VoipPushToken is not null
            && _ringSenders.TryGetValue("apns", out var apns) && apns.IsConfigured)
            return new RingTarget(apns, r.VoipPushToken, SealedChannel.Voip, Sealed: false);
        if (r.PushPlatform == PushRegistration.GatewayPlatform && r.PushProviderClass == "fcm" && r.PushRingCalls
            && r.PushToken is not null && gatewayUsable)
            return new RingTarget(null, r.PushToken, SealedChannel.Alert, Sealed: true);
        if (r.PushPlatform == "fcm" && r.PushRingCalls && r.PushToken is not null
            && _ringSenders.TryGetValue("fcm", out var fcm) && fcm.IsConfigured)
            return new RingTarget(fcm, r.PushToken, SealedChannel.Alert, Sealed: false);
        return null;
    }

    private static Task<RingRegistration?> RingRegistrationAsync(AppDbContext db, Guid deviceId) =>
        db.Devices.AsNoTracking().Where(d => d.DeviceId == deviceId)
            .Select(d => new RingRegistration(d.VoipPushToken, d.VoipPushSealed, d.PushToken, d.PushPlatform,
                d.PushProviderClass, d.PushRingCalls, d.PushLocale, d.PushKey))
            .FirstOrDefaultAsync();

    /// <summary>
    /// R2: true when an offer to this offline device can RING it (a VoIP
    /// registration, or Android registered with ringCalls, sealed or legacy,
    /// whose sender is configured). Everything else keeps the legacy
    /// "unavailable" + alert push path. False on any error, which is the old,
    /// safe behaviour. <paramref name="callId"/>: the call that would ring;
    /// a gateway route needs it to be a UUID.
    /// </summary>
    public virtual async Task<bool> CanRingAsync(Guid deviceId, string? callId = null)
    {
        try
        {
            using var scope = _scopeFactory.CreateScope();
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            return RingRoute(await RingRegistrationAsync(db, deviceId), voipAllowed: true, callId) is not null;
        }
        catch (Exception ex)
        {
            _logger.LogWarning(ex, "Ring capability lookup for device {DeviceId} failed", deviceId);
            return false;
        }
    }

    /// <summary>
    /// The ring push for a pending call: VoIP on iOS, data-only FCM on
    /// Android, directly or through the gateway. Replaces the alert
    /// incoming_call push for this device (never both). Never throws.
    /// </summary>
    public virtual Task SendRingPushAsync(Guid deviceId, PushNotification notification) =>
        SendRingCoreAsync(deviceId, notification, voipAllowed: true);

    /// <summary>
    /// R6: Android only. iOS gets nothing, because every VoIP push must be
    /// reported to CallKit as a NEW call; the app learns about the
    /// cancellation from the "cancelled" signal on its next connect. Sealed
    /// or not, a VoIP registration never receives a cancel.
    /// </summary>
    public virtual Task SendCallCancelledPushAsync(Guid deviceId, PushNotification notification) =>
        SendRingCoreAsync(deviceId, notification, voipAllowed: false);

    private async Task SendRingCoreAsync(Guid deviceId, PushNotification notification, bool voipAllowed)
    {
        try
        {
            using var scope = _scopeFactory.CreateScope();
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            var registration = await RingRegistrationAsync(db, deviceId);
            if (RingRoute(registration, voipAllowed, notification.CallId) is not { } route) return;

            if (route.Sealed)
            {
                var gatewayResult = await _gateway!.SendRingAsync(route.Token, registration!.PushKey!, notification,
                    registration.PushLocale, CancellationToken.None);
                await HandleGatewayResultAsync(db, deviceId, route.Channel, route.Token, gatewayResult);
                return;
            }

            var result = await route.Direct!.SendRingAsync(route.Token, notification, CancellationToken.None);
            if (result != PushSendResult.TokenInvalid) return;

            _logger.LogInformation("{Platform} ring token for device {DeviceId} is no longer valid, clearing it",
                route.Direct.Platform, deviceId);
            var token = route.Token;
            if (route.Direct.Platform == "apns")
                // Only the VoIP token: the alert token is a different token
                // and may still be perfectly valid for messages.
                await db.Devices.Where(d => d.DeviceId == deviceId && d.VoipPushToken == token)
                    .ExecuteUpdateAsync(s => s.SetProperty(d => d.VoipPushToken, (string?)null));
            else
                await ClearPushTokenAsync(db, deviceId, token);
        }
        catch (Exception ex)
        {
            _logger.LogWarning(ex, "Ring push to device {DeviceId} failed", deviceId);
        }
    }

    private async Task DispatchAsync(AppDbContext db, AlertTarget target, PushNotification notification)
    {
        if (target.BackgroundSync && notification.IsChatMessage)
            notification = notification with { BackgroundSync = true };
        if (target.Platform == PushRegistration.GatewayPlatform)
        {
            await DispatchSealedAsync(db, target, notification);
            return;
        }

        if (target.Platform is null || !_senders.TryGetValue(target.Platform, out var sender))
        {
            _logger.LogWarning("Unknown push platform '{Platform}' for device {DeviceId}", target.Platform,
                target.DeviceId);
            return;
        }

        // No cancellation token on purpose: the hub call that triggered the
        // push may end (caller disconnects) while the push is still useful.
        var result = await sender.SendAsync(target.Token, notification, target.Locale, CancellationToken.None);
        if (result != PushSendResult.TokenInvalid) return;

        // Provider confirmed the token is dead. Clear only the exact token we
        // just used: if it was rotated mid-request, the new token (already
        // saved by the client's re-registration) must survive this update.
        _logger.LogInformation("{Platform} token for device {DeviceId} is no longer valid, clearing it",
            target.Platform, target.DeviceId);
        await ClearPushTokenAsync(db, target.DeviceId, target.Token);
    }

    private async Task DispatchSealedAsync(AppDbContext db, AlertTarget target, PushNotification notification)
    {
        // Section 4.3: with the gateway switched off a sealed row is kept but
        // cannot be used. Skip and count, never clear: the device registers
        // legacy (or seals again) at its next start.
        if (!GatewayOn || target.PushKey is not { Length: PushData.KeyLength })
        {
            var skipped = Interlocked.Increment(ref _skippedWhileDisabled);
            _logger.LogWarning("Sealed push for device {DeviceId} skipped, push gateway not configured " +
                               "({Skipped} skipped since start)", target.DeviceId, skipped);
            return;
        }

        var result = await _gateway!.SendAlertAsync(target.Token, target.PushKey, notification, target.Locale,
            CancellationToken.None);
        await HandleGatewayResultAsync(db, target.DeviceId, SealedChannel.Alert, target.Token, result);
    }

    /// <summary>
    /// Compare-and-clear (section 4.2): "dead" clears the channel that was
    /// used, three consecutive "rejected" for the same stored value too, both
    /// only WHERE the column still holds the exact value that was sent, so a
    /// token the device replaced while the push was in flight survives.
    /// "retry" and "disabled" never clear anything.
    /// </summary>
    private async Task HandleGatewayResultAsync(AppDbContext db, Guid deviceId, SealedChannel channel,
        string sentValue, GatewayPushResult result)
    {
        var key = (deviceId, channel);
        if (result != GatewayPushResult.Rejected)
        {
            if (result != GatewayPushResult.Retry && result != GatewayPushResult.Disabled)
                _rejections.TryRemove(key, out _);
            if (result != GatewayPushResult.Dead) return;
        }
        else
        {
            var hash = Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(
                System.Text.Encoding.UTF8.GetBytes(sentValue)));
            var entry = _rejections.AddOrUpdate(key, (hash, 1),
                (_, old) => old.ValueHash == hash ? (hash, old.Count + 1) : (hash, 1));
            if (entry.Count < RejectedLimit) return;
            _rejections.TryRemove(key, out _);
        }

        _logger.LogInformation("Sealed {Channel} registration of device {DeviceId} answered {Result}, clearing it",
            channel, deviceId, result);
        if (channel == SealedChannel.Voip)
            await db.Devices.Where(d => d.DeviceId == deviceId && d.VoipPushSealed == sentValue)
                .ExecuteUpdateAsync(s => s
                    .SetProperty(d => d.VoipPushSealed, (string?)null)
                    .SetProperty(d => d.VoipGatewayKeyId, (string?)null)
                    .SetProperty(d => d.PushKey, d => d.PushPlatform == PushRegistration.GatewayPlatform
                        ? d.PushKey
                        : null));
        else
            await ClearPushTokenAsync(db, deviceId, sentValue);
    }

    /// <summary>
    /// Clears the alert channel, legacy or sealed, only while it still holds
    /// <paramref name="token"/>. The push key stays when the VoIP channel is
    /// sealed and still needs it.
    /// </summary>
    private static Task ClearPushTokenAsync(AppDbContext db, Guid deviceId, string token) =>
        db.Devices
            .Where(d => d.DeviceId == deviceId && d.PushToken == token)
            .ExecuteUpdateAsync(s => s
                .SetProperty(d => d.PushToken, (string?)null)
                .SetProperty(d => d.PushPlatform, (string?)null)
                .SetProperty(d => d.PushLocale, (string?)null)
                .SetProperty(d => d.PushProviderClass, (string?)null)
                .SetProperty(d => d.PushGatewayKeyId, (string?)null)
                .SetProperty(d => d.PushKey, d => d.VoipPushSealed != null ? d.PushKey : null)
                // ringCalls describes the app behind THIS token; a new token
                // registers it again.
                .SetProperty(d => d.PushRingCalls, false));
}

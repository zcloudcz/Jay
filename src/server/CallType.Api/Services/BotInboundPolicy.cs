using Microsoft.EntityFrameworkCore;
using CallType.Api.Data;
using CallType.Api.Models;

namespace CallType.Api.Services;

/// <summary>
/// Server side of a bot's inbound policy (spec 2026-11-09-bot-access A2,
/// extended by spaces arch-delegation.md section 6): which recipient devices
/// of a send must NOT get their copy because they are bots in mode "owners"
/// and the sender (1:1) or the group (group send) does not qualify.
///
/// WHY the caller silently skips those copies instead of failing the send:
/// an error would tell any stranger whether a handle is a bot, and whose
/// (bot-access A2: "no oracle"). The sender gets the same ack as a success.
/// </summary>
public class BotInboundPolicy(AppDbContext db)
{
    public const string ModeOpen = "open";
    public const string ModeOwners = "owners";

    /// <summary>
    /// Most owner identities one policy may name, handles and ownerIds
    /// together (arch-delegation.md 6: the root owner plus 49 grantees).
    /// </summary>
    public const int MaxOwners = 50;

    /// <summary>Most spaces whose open channels a policy admits.</summary>
    public const int MaxSpaces = 20;

    /// <summary>Most spaces whose members may write the bot 1:1.</summary>
    public const int MaxDirectSpaces = 20;

    /// <summary>Most groups (or channels) a policy admits by id.</summary>
    public const int MaxGroups = 40;

    /// <summary>
    /// The devices of <paramref name="recipients"/> that must not receive
    /// this send. <paramref name="groupMembers"/> are the group's member
    /// identities for a group send, null for a 1:1 send;
    /// <paramref name="groupId"/> is the group of a group send.
    /// ONE query over the recipients, and only bots in mode "owners" come
    /// back, so a send without such a bot costs one cheap primary-key lookup.
    /// The space and group lookups run only when the owner rule did not
    /// already admit the send AND the bot has a matching grant list.
    /// </summary>
    public async Task<HashSet<Guid>> BlockedAsync(Guid senderPrimary, IReadOnlyCollection<Guid> recipients,
        IReadOnlyCollection<Guid>? groupMembers, CancellationToken ct, Guid? groupId = null,
        bool spacePeersAdmitted = false)
    {
        if (recipients.Count == 0) return [];
        var bots = await db.Devices.AsNoTracking()
            .Where(d => recipients.Contains(d.DeviceId) && d.IsBot && d.BotInboundMode == ModeOwners)
            .Select(d => new
            {
                d.DeviceId, d.BotInboundOwnerIds, d.BotInboundSpaceIds, d.BotInboundDirectSpaceIds,
                d.BotInboundGroupIds,
            })
            .ToListAsync(ct);
        var blocked = new HashSet<Guid>();
        // The channel's space and visibility, loaded at most once per send.
        var channelLoaded = false;
        Guid? channelSpace = null;
        string? channelVisibility = null;
        foreach (var bot in bots)
        {
            var owners = bot.BotInboundOwnerIds ?? [];
            // The bot itself (its own copies) always passes.
            if (senderPrimary == bot.DeviceId) continue;
            if (groupMembers is null)
            {
                if (owners.Contains(senderPrimary)) continue;
                if (bot.BotInboundDirectSpaceIds is { Count: > 0 } direct
                    && await SharesDirectSpaceAsync(bot.DeviceId, senderPrimary, direct, ct)) continue;
                // The identity-bound relay (space keys): membership admits.
                if (spacePeersAdmitted && await SharesSpaceAsync(bot.DeviceId, senderPrimary, ct)) continue;
                blocked.Add(bot.DeviceId);
                continue;
            }
            // Group rule: membership at send time, so removing the last
            // owner from a group cuts the bot off from it at once.
            if (owners.Any(o => groupMembers.Contains(o))) continue;
            if (groupId is { } gid)
            {
                // A group grant (or a channel named by a grant's "in") admits
                // exactly that group, private channels included.
                if (bot.BotInboundGroupIds?.Contains(gid) == true) continue;
                if (bot.BotInboundSpaceIds is { Count: > 0 } spaces)
                {
                    if (!channelLoaded)
                    {
                        var row = await db.Groups.AsNoTracking().Where(g => g.GroupId == gid)
                            .Select(g => new { g.SpaceId, g.Visibility }).FirstOrDefaultAsync(ct);
                        (channelSpace, channelVisibility, channelLoaded) = (row?.SpaceId, row?.Visibility, true);
                    }
                    // WHY only OPEN channels: a space grant must never feed a
                    // private channel the bot happens to be in; that needs
                    // the channel's own id in groupIds.
                    if (channelSpace is { } sid && spaces.Contains(sid)
                        && channelVisibility == Group.VisibilityOpen) continue;
                }
            }
            blocked.Add(bot.DeviceId);
        }
        return blocked;
    }

    /// <summary>
    /// True when the sender and the bot are both current members of any
    /// space that is not deleted. Used only by the identity-bound relay
    /// (MessengerHub.IdentityBound), which carries space and channel keys.
    ///
    /// WHY membership and not a grant: a bot that is a member of a space
    /// needs the space key (and the key of its private channels) from
    /// whoever rotates or admits, and that is any owner, admin, manager or
    /// linked device of one, usually not an owner of the BOT. The 1:1 rule
    /// (owners, directSpaceIds) dropped those keys silently while the
    /// sender recorded them as delivered, so a restricted bot went blind
    /// after the first rotation by somebody else. The grant lists keep
    /// deciding what reaches the bot as a MESSAGE: the bot runtime reads
    /// only key messages from a space peer it would not otherwise admit.
    /// </summary>
    private Task<bool> SharesSpaceAsync(Guid bot, Guid senderPrimary, CancellationToken ct) =>
        db.SpaceMembers.AsNoTracking()
            .Where(m => m.DeviceId == senderPrimary && m.Space.DeletedAt == null)
            .AnyAsync(m => db.SpaceMembers.Any(b => b.SpaceId == m.SpaceId && b.DeviceId == bot), ct);

    /// <summary>
    /// True when the sender and the bot are both current members of one of
    /// the bot's direct spaces (a deleted space admits nobody). The bot's
    /// own membership is checked too, so a bot that left a space stops
    /// admitting its members before it republishes its policy.
    /// </summary>
    private Task<bool> SharesDirectSpaceAsync(Guid bot, Guid senderPrimary, List<Guid> spaces,
        CancellationToken ct) =>
        db.SpaceMembers.AsNoTracking()
            .Where(m => m.DeviceId == senderPrimary && spaces.Contains(m.SpaceId) && m.Space.DeletedAt == null)
            .AnyAsync(m => db.SpaceMembers.Any(b => b.SpaceId == m.SpaceId && b.DeviceId == bot), ct);
}

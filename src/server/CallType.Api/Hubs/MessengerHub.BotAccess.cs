// ---------------------------------------------------------------------------
// MessengerHub.BotAccess.cs - bot inbound policy on the send paths
// ---------------------------------------------------------------------------
// Spec docs/superpowers/specs/2026-11-09-bot-access.md A2. The send methods
// in MessengerHub.cs call BotBlockedAsync after their own validation and
// leave the returned devices out of the queue. The caller sees the same
// ack as for a delivered message, so the hub never tells a stranger whether
// a handle is a bot or who owns it.
// ---------------------------------------------------------------------------

namespace CallType.Api.Hubs;

public partial class MessengerHub
{
    /// <summary>
    /// Recipient devices of this send that are bots in mode "owners" and
    /// must not get it: a 1:1 sender (<paramref name="groupMembers"/> null)
    /// that is not an owner identity (or member of an allowed direct space),
    /// or a group without an owner member that is neither an allowed group
    /// nor an open channel of an allowed space (arch-delegation.md 6).
    /// </summary>
    private Task<HashSet<Guid>> BotBlockedAsync(Guid senderPrimary, IEnumerable<Guid> recipients,
        IReadOnlyCollection<Guid>? groupMembers, Guid? groupId = null, bool spacePeersAdmitted = false) =>
        botPolicy.BlockedAsync(senderPrimary, recipients.ToList(), groupMembers, Context.ConnectionAborted, groupId,
            spacePeersAdmitted);
}

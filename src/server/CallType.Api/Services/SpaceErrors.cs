// ---------------------------------------------------------------------------
// SpaceErrors.cs - typed refusals and deferred hub events of the spaces API
// ---------------------------------------------------------------------------
// Space mutations run in ONE transaction under the space row lock. Throwing a
// SpaceException anywhere inside it rolls everything back (the transaction is
// disposed without a commit), which is what "any refusal leaves no row at
// all" (arch-spaces-channels.md 3.4, 3.5) needs without a result type
// threaded through every helper.
// ---------------------------------------------------------------------------

namespace CallType.Api.Services;

public sealed class SpaceException(int status, string code, IReadOnlyDictionary<string, object?>? extra = null)
    : Exception(code)
{
    public int Status { get; } = status;
    public string Code { get; } = code;
    public IReadOnlyDictionary<string, object?>? Extra { get; } = extra;

    /// <summary>{error, code} like the group endpoints, plus the documented extras (missing, spaceId).</summary>
    public IResult ToResult()
    {
        var body = new Dictionary<string, object?> { ["error"] = Code, ["code"] = Code };
        if (Extra is not null)
            foreach (var (key, value) in Extra) body[key] = value;
        return Results.Json(body, statusCode: Status);
    }
}

/// <summary>
/// Hub events collected during a mutation and sent only AFTER the commit
/// (a client refetches on an event and must see the committed state). The
/// recipients are IDENTITIES resolved inside the transaction, so they reflect
/// exactly the state the mutation produced; their devices are expanded at
/// send time.
/// </summary>
public sealed class SpaceChangeBatch
{
    internal readonly List<SpaceChangedEvent> Events = [];

    /// <summary>
    /// Channel groups whose members get the legacy GroupChanged hint, each
    /// with the identities that must ALSO hear it (removed or former
    /// members). The extras are kept per group on purpose: one shared set
    /// would send every group id of the batch (private channels included)
    /// to every extra identity, e.g. all private channel ids of a deleted
    /// space to every former member.
    /// </summary>
    internal readonly Dictionary<Guid, HashSet<Guid>> GroupsChanged = [];

    public void Add(IEnumerable<Guid> identities, Guid spaceId, string reason, Guid? scopeId = null) =>
        Events.Add(new SpaceChangedEvent(identities.ToHashSet(), spaceId, reason, scopeId));

    /// <summary>Queues GroupChanged for the group's current members plus <paramref name="extra"/>.</summary>
    public void GroupChanged(Guid groupId, IEnumerable<Guid>? extra = null)
    {
        if (!GroupsChanged.TryGetValue(groupId, out var set)) GroupsChanged[groupId] = set = [];
        if (extra is not null) set.UnionWith(extra);
    }

    public void GroupsChangedAll(IEnumerable<Guid> groupIds)
    {
        foreach (var id in groupIds) GroupChanged(id);
    }
}

internal sealed record SpaceChangedEvent(HashSet<Guid> Identities, Guid SpaceId, string Reason, Guid? ScopeId);

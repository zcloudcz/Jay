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

    /// <summary>Channel groups whose members get the legacy GroupChanged hint.</summary>
    internal readonly HashSet<Guid> GroupsChanged = [];

    /// <summary>Identities that must also hear GroupChanged (removed members).</summary>
    internal readonly HashSet<Guid> GroupChangedExtra = [];

    public void Add(IEnumerable<Guid> identities, Guid spaceId, string reason, Guid? scopeId = null) =>
        Events.Add(new SpaceChangedEvent(identities.ToHashSet(), spaceId, reason, scopeId));
}

internal sealed record SpaceChangedEvent(HashSet<Guid> Identities, Guid SpaceId, string Reason, Guid? ScopeId);

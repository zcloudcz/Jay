// ---------------------------------------------------------------------------
// GroupCallOptions.cs - limits of mesh group calls
// ---------------------------------------------------------------------------
// Bound from the "GroupCalls" section (GroupCalls__MaxVideoParticipants etc.).
// Contract and the reasoning behind the defaults:
// docs/superpowers/specs/2026-11-08-group-calls.md (G2, G12, section 6).
// ---------------------------------------------------------------------------

namespace CallType.Api.Configuration;

public class GroupCallOptions
{
    public const string SectionName = "GroupCalls";

    /// <summary>
    /// Participants in a voice group call. Full mesh: each phone sends its
    /// audio N-1 times (about 50 kbit/s each), so 6 stays near 250 kbit/s.
    /// </summary>
    public int MaxAudioParticipants { get; set; } = 6;

    /// <summary>
    /// Participants in a video group call. 4 = 3 encoders and about
    /// 1.65 Mbit/s uplink per phone at the 500 kbit/s per-sender cap.
    /// </summary>
    public int MaxVideoParticipants { get; set; } = 4;

    /// <summary>
    /// How long a participant whose SignalR connection dropped stays in the
    /// roster. WebRTC media can survive a short signalling outage; a rejoin
    /// inside this window keeps the participant without a roster change.
    /// </summary>
    public int ReconnectGraceSeconds { get; set; } = 20;
}

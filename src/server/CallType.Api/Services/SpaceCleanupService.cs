// ---------------------------------------------------------------------------
// SpaceCleanupService.cs - retention of space invites and staged rekeys
// ---------------------------------------------------------------------------
// arch-spaces-channels.md 3.1: revoked, expired and used-up invites are
// purged 30 days after they died (the README metadata table promises that
// retention); staged rekeys (SpaceRekeys, SpaceRekeyBlobs) live at most 24
// hours. Hourly, like MessageCleanupService; the work is SpaceInviteService.PurgeAsync.
// ---------------------------------------------------------------------------

namespace CallType.Api.Services;

public class SpaceCleanupService(IServiceScopeFactory scopeFactory, ILogger<SpaceCleanupService> logger)
    : BackgroundService
{
    private static readonly TimeSpan CleanupInterval = TimeSpan.FromHours(1);

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        while (!stoppingToken.IsCancellationRequested)
        {
            try
            {
                await RunOnceAsync(stoppingToken);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                // A transient DB failure must not kill the service; the next pass retries.
                logger.LogError(ex, "Error during space cleanup");
            }
            await Task.Delay(CleanupInterval, stoppingToken);
        }
    }

    /// <summary>One pass. Internal so tests can run it without the timer loop.</summary>
    internal async Task<(int Invites, int Rekeys)> RunOnceAsync(CancellationToken ct)
    {
        using var scope = scopeFactory.CreateScope();
        var purged = await scope.ServiceProvider.GetRequiredService<SpaceInviteService>().PurgeAsync(ct);
        if (purged.Invites + purged.Rekeys > 0)
            logger.LogInformation("Space cleanup purged {Invites} invites and {Rekeys} staged rekeys",
                purged.Invites, purged.Rekeys);
        return purged;
    }
}

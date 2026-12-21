// ---------------------------------------------------------------------------
// SpaceChannelCreateCostTests.cs - what POST /spaces/{id}/channels costs (S2)
// ---------------------------------------------------------------------------
// Owner report (1.9.0, S2): "creating a channel takes long, expected ~1 s".
// The client now waits for exactly this one request, so its server cost is
// the whole wait. This measures it on the real endpoint against the shared
// test Postgres: SQL commands per create and wall time, for a small and a
// larger space, and guards the one thing that would make it slow in a big
// space: a query count that grows with the number of members (N+1).
// The numbers are printed (spec 2026-12-21-call-ring-fix-and-bug-report,
// S2); only the growth is asserted, wall time depends on the machine.
// ---------------------------------------------------------------------------

using System.Diagnostics;
using System.Net.Http.Headers;
using FluentAssertions;
using Microsoft.AspNetCore.Hosting;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using CallType.Api.Tests.TestFixtures;
using Xunit.Abstractions;

namespace CallType.Api.Tests.Endpoints;

public class SpaceChannelCreateCostTests(ITestOutputHelper output) : SpaceTestBase
{
    /// <summary>Counts EF Core's "Executed DbCommand" events (id 20101).</summary>
    private sealed class SqlCounter : ILoggerProvider, ILogger
    {
        private int _count;
        public int Count => Volatile.Read(ref _count);
        public void Reset() => Volatile.Write(ref _count, 0);
        public ILogger CreateLogger(string categoryName) => this;
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
        public bool IsEnabled(LogLevel logLevel) => logLevel >= LogLevel.Information;
        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception,
            Func<TState, Exception?, string> formatter)
        {
            if (eventId.Id == 20101) Interlocked.Increment(ref _count);
        }
        public void Dispose() { }
    }

    private async Task<(int OpenSql, long OpenMs, int PrivateSql, long PrivateMs)> MeasureAsync(int members)
    {
        var owner = await DeviceAsync();
        var space = await CreateSpaceAsync(owner.Http);
        var people = new List<Guid>();
        for (var i = 0; i < members - 1; i++)
        {
            var d = await DeviceAsync();
            await AddMemberAsync(owner.Http, space.SpaceId, d.Id);
            people.Add(d.Id);
        }

        var counter = new SqlCounter();
        await using var measured = Factory.WithWebHostBuilder(b => b.ConfigureLogging(l =>
        {
            l.AddProvider(counter);
            l.AddFilter<SqlCounter>("Microsoft.EntityFrameworkCore.Database.Command", LogLevel.Information);
        }));
        var http = measured.CreateClient();
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", owner.Token);
        // Warm the second host (JIT, EF model, connection pool): the first
        // request of a process is not what a user waits for.
        await CreateChannelAsync(http, space.SpaceId, "open");
        await CreateChannelAsync(http, space.SpaceId, "private", people.Take(1).ToArray());

        counter.Reset();
        var clock = Stopwatch.StartNew();
        await CreateChannelAsync(http, space.SpaceId, "open");
        var (openSql, openMs) = (counter.Count, clock.ElapsedMilliseconds);

        counter.Reset();
        clock.Restart();
        await CreateChannelAsync(http, space.SpaceId, "private", people.Take(5).ToArray());
        var (privateSql, privateMs) = (counter.Count, clock.ElapsedMilliseconds);

        output.WriteLine($"S2 members={members}: open channel {openSql} SQL commands, {openMs} ms; " +
                         $"private channel with {Math.Min(5, people.Count)} picked members {privateSql} SQL commands, {privateMs} ms");
        return (openSql, openMs, privateSql, privateMs);
    }

    [Fact]
    public async Task Creating_a_channel_costs_the_same_number_of_queries_in_a_small_and_a_larger_space()
    {
        var small = await MeasureAsync(6);
        var large = await MeasureAsync(30);

        small.OpenSql.Should().BeGreaterThan(0, "the counter must see the endpoint's commands");
        // An open channel takes every human of the space: 5 rows there, 29
        // here. A few commands of slack for batching thresholds; a query per
        // member would add 24.
        large.OpenSql.Should().BeLessThanOrEqualTo(small.OpenSql + 4,
            "the number of queries must not grow with the members of the space (N+1)");
        large.PrivateSql.Should().BeLessThanOrEqualTo(small.PrivateSql + 4,
            "same for a private channel with the same number of picked members");
    }
}

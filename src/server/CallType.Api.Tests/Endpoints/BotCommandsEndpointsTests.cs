// ---------------------------------------------------------------------------
// BotCommandsEndpointsTests.cs - agent messaging contract section 4 (server)
// ---------------------------------------------------------------------------
// Covers PUT/GET /devices/{id}/bot-commands: self-only and bot-only write,
// validation (problem+json error invalid_bot_commands), clear by empty list,
// read by any authenticated device, 404 and 401.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using FluentAssertions;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using CallType.Api.Data;
using CallType.Api.Models;
using CallType.Api.Tests.TestFixtures;

namespace CallType.Api.Tests.Endpoints;

public class BotCommandsEndpointsTests : IntegrationTestBase
{
    /// <summary>Registers a device with its own authenticated client, leaving the shared Client anonymous.</summary>
    private async Task<(Guid Id, HttpClient Http)> DeviceAsync(bool isBot = false)
    {
        var reg = await Client.PostAsJsonAsync("/devices", new
        {
            identityKey = Convert.ToBase64String([0x01, 0x02, 0x03]),
            signedPreKey = Convert.ToBase64String([0x04, 0x05, 0x06]),
            isBot
        });
        reg.StatusCode.Should().Be(HttpStatusCode.Created);
        var body = await reg.Content.ReadFromJsonAsync<JsonElement>();
        var id = Guid.Parse(body.GetProperty("deviceId").GetString()!);
        var tokenResponse = await Client.PostAsJsonAsync("/auth/token",
            new { deviceId = id, deviceSecret = body.GetProperty("deviceSecret").GetString() });
        var token = (await tokenResponse.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("token").GetString()!;
        var http = Factory.CreateClient();
        http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
        return (id, http);
    }

    private static Task<HttpResponseMessage> PutRawAsync(HttpClient http, Guid id, string json) =>
        http.PutAsync($"/devices/{id}/bot-commands", new StringContent(json, Encoding.UTF8, "application/json"));

    private static async Task<List<(string Command, string Description)>> CommandsOf(HttpResponseMessage response)
    {
        var body = await response.Content.ReadFromJsonAsync<JsonElement>();
        return body.GetProperty("commands").EnumerateArray()
            .Select(c => (c.GetProperty("command").GetString()!, c.GetProperty("description").GetString()!))
            .ToList();
    }

    private static async Task ShouldBeProblem(HttpResponseMessage response, HttpStatusCode status, string error)
    {
        response.StatusCode.Should().Be(status);
        response.Content.Headers.ContentType!.MediaType.Should().Be("application/problem+json");
        (await response.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("error").GetString().Should().Be(error);
    }

    [Fact]
    public async Task Bot_sets_commands_and_another_device_reads_them()
    {
        var bot = await DeviceAsync(isBot: true);
        var human = await DeviceAsync();

        var put = await PutRawAsync(bot.Http, bot.Id,
            """{"commands":[{"command":"help","description":"  Show help  "},{"command":"start_2","description":"Start"}]}""");

        put.StatusCode.Should().Be(HttpStatusCode.OK);
        // Returned "as stored": description trimmed, order kept.
        (await CommandsOf(put)).Should().Equal(("help", "Show help"), ("start_2", "Start"));

        var get = await human.Http.GetAsync($"/devices/{bot.Id}/bot-commands");
        get.StatusCode.Should().Be(HttpStatusCode.OK);
        (await CommandsOf(get)).Should().Equal(("help", "Show help"), ("start_2", "Start"));
    }

    [Fact]
    public async Task Get_before_any_put_returns_empty_list()
    {
        var bot = await DeviceAsync(isBot: true);
        var human = await DeviceAsync();

        var get = await human.Http.GetAsync($"/devices/{bot.Id}/bot-commands");

        get.StatusCode.Should().Be(HttpStatusCode.OK);
        (await CommandsOf(get)).Should().BeEmpty();
    }

    [Fact]
    public async Task Empty_list_clears_the_commands()
    {
        var bot = await DeviceAsync(isBot: true);
        (await PutRawAsync(bot.Http, bot.Id, """{"commands":[{"command":"help","description":"Help"}]}"""))
            .StatusCode.Should().Be(HttpStatusCode.OK);

        var clear = await PutRawAsync(bot.Http, bot.Id, """{"commands":[]}""");

        clear.StatusCode.Should().Be(HttpStatusCode.OK);
        (await CommandsOf(clear)).Should().BeEmpty();
        (await CommandsOf(await bot.Http.GetAsync($"/devices/{bot.Id}/bot-commands"))).Should().BeEmpty();
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        (await db.Devices.Where(d => d.DeviceId == bot.Id).Select(d => d.BotCommandsJson).SingleAsync())
            .Should().BeNull();
    }

    [Fact]
    public async Task Another_device_cannot_set_a_bots_commands()
    {
        var bot = await DeviceAsync(isBot: true);
        var otherBot = await DeviceAsync(isBot: true);

        var response = await PutRawAsync(otherBot.Http, bot.Id, """{"commands":[{"command":"evil","description":"x"}]}""");

        response.StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await CommandsOf(await otherBot.Http.GetAsync($"/devices/{bot.Id}/bot-commands"))).Should().BeEmpty();
    }

    [Fact]
    public async Task Non_bot_device_gets_403_not_a_bot()
    {
        var human = await DeviceAsync();

        var response = await PutRawAsync(human.Http, human.Id, """{"commands":[{"command":"help","description":"Help"}]}""");

        await ShouldBeProblem(response, HttpStatusCode.Forbidden, "not_a_bot");
    }

    [Fact]
    public async Task Get_for_non_bot_returns_empty_list()
    {
        var human = await DeviceAsync();
        var other = await DeviceAsync();
        // Even a value smuggled into the column directly is never shown for a
        // human device: the menu is a bot-only feature.
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.Devices.Where(d => d.DeviceId == human.Id).ExecuteUpdateAsync(s =>
                s.SetProperty(d => d.BotCommandsJson, """[{"command":"x","description":"y"}]"""));
        }

        var get = await other.Http.GetAsync($"/devices/{human.Id}/bot-commands");

        get.StatusCode.Should().Be(HttpStatusCode.OK);
        (await CommandsOf(get)).Should().BeEmpty();
    }

    [Fact]
    public async Task Get_unknown_device_is_404()
    {
        var caller = await DeviceAsync();

        var get = await caller.Http.GetAsync($"/devices/{Guid.NewGuid()}/bot-commands");

        get.StatusCode.Should().Be(HttpStatusCode.NotFound);
    }

    [Fact]
    public async Task Unauthenticated_requests_are_401()
    {
        var bot = await DeviceAsync(isBot: true);

        (await Client.GetAsync($"/devices/{bot.Id}/bot-commands")).StatusCode.Should().Be(HttpStatusCode.Unauthorized);
        (await PutRawAsync(Client, bot.Id, """{"commands":[]}""")).StatusCode.Should().Be(HttpStatusCode.Unauthorized);
    }

    public static TheoryData<string> InvalidBodies()
    {
        var data = new TheoryData<string>
        {
            """{}""",
            """{"commands":null}""",
            """{"commands":[null]}""",
            """{"commands":[{"command":"Help","description":"x"}]}""",
            """{"commands":[{"command":"/help","description":"x"}]}""",
            """{"commands":[{"command":"he lp","description":"x"}]}""",
            """{"commands":[{"command":"","description":"x"}]}""",
            """{"commands":[{"description":"x"}]}""",
            $$"""{"commands":[{"command":"{{new string('a', 33)}}","description":"x"}]}""",
            """{"commands":[{"command":"help","description":"a"},{"command":"help","description":"b"}]}""",
            """{"commands":[{"command":"help","description":""}]}""",
            """{"commands":[{"command":"help","description":"   "}]}""",
            """{"commands":[{"command":"help"}]}""",
            $$"""{"commands":[{"command":"help","description":"{{new string('d', 101)}}"}]}""",
        };
        var tooMany = Enumerable.Range(0, 51).Select(i => new { command = $"c{i}", description = "d" });
        data.Add(JsonSerializer.Serialize(new { commands = tooMany }));
        return data;
    }

    [Theory]
    [MemberData(nameof(InvalidBodies))]
    public async Task Invalid_commands_are_a_400_problem(string json)
    {
        var bot = await DeviceAsync(isBot: true);

        var response = await PutRawAsync(bot.Http, bot.Id, json);

        await ShouldBeProblem(response, HttpStatusCode.BadRequest, "invalid_bot_commands");
    }

    [Fact]
    public async Task Limits_are_inclusive()
    {
        var bot = await DeviceAsync(isBot: true);
        var fifty = Enumerable.Range(0, 50).Select(i => new { command = $"c{i}", description = "d" }).ToList();
        fifty[0] = new { command = new string('a', 32), description = "  " + new string('d', 100) + "  " };

        var response = await bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-commands", new { commands = fifty });

        response.StatusCode.Should().Be(HttpStatusCode.OK);
        var stored = await CommandsOf(response);
        stored.Should().HaveCount(50);
        stored[0].Should().Be((new string('a', 32), new string('d', 100)));
    }

    // -----------------------------------------------------------------------
    // PUT/GET /devices/{id}/bot-policy (spec 2026-11-09-bot-access A1)
    // -----------------------------------------------------------------------

    private static async Task<string> HandleOf((Guid Id, HttpClient Http) device) =>
        (await (await device.Http.GetAsync($"/devices/{device.Id}/profile")).Content.ReadFromJsonAsync<JsonElement>())
            .GetProperty("userHandle").GetString()!;

    [Fact]
    public async Task Bot_policy_defaults_to_open_and_round_trips_owners_as_handles()
    {
        var bot = await DeviceAsync(isBot: true);
        var owner = await DeviceAsync();
        var handle = await HandleOf(owner);

        var initial = await bot.Http.GetFromJsonAsync<JsonElement>($"/devices/{bot.Id}/bot-policy");
        initial.GetProperty("mode").GetString().Should().Be("open");

        // Lower case and duplicates are normalized.
        var put = await bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-policy",
            new { mode = "OWNERS", owners = new[] { handle.ToLowerInvariant(), handle } });
        put.StatusCode.Should().Be(HttpStatusCode.OK);
        var read = await bot.Http.GetFromJsonAsync<JsonElement>($"/devices/{bot.Id}/bot-policy");
        read.GetProperty("mode").GetString().Should().Be("owners");
        read.GetProperty("owners").EnumerateArray().Select(o => o.GetString()).Should().Equal(handle);

        // Back to open clears the owners.
        (await bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-policy", new { mode = "open", owners = new[] { handle } }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        var row = await db.Devices.AsNoTracking().SingleAsync(d => d.DeviceId == bot.Id);
        row.BotInboundMode.Should().Be("open");
        row.BotInboundOwnerIds.Should().BeNull();
    }

    [Fact]
    public async Task Bot_policy_is_self_only_bot_only_and_validated()
    {
        var bot = await DeviceAsync(isBot: true);
        var human = await DeviceAsync();
        var handle = await HandleOf(human);

        // Another device may neither write nor READ it (the owner list must
        // not leak, spec A2 "no oracle").
        (await human.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-policy", new { mode = "open" }))
            .StatusCode.Should().Be(HttpStatusCode.Forbidden);
        (await human.Http.GetAsync($"/devices/{bot.Id}/bot-policy")).StatusCode.Should().Be(HttpStatusCode.Forbidden);
        // A human device cannot set one for itself.
        await ShouldBeProblem(await human.Http.PutAsJsonAsync($"/devices/{human.Id}/bot-policy",
            new { mode = "owners", owners = new[] { handle } }), HttpStatusCode.Forbidden, "not_a_bot");

        await ShouldBeProblem(await bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-policy",
            new { mode = "everyone" }), HttpStatusCode.BadRequest, "invalid_bot_policy");
        await ShouldBeProblem(await bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-policy",
            new { mode = "owners", owners = new[] { "CT-ZZZZ-ZZZZ" } }), HttpStatusCode.BadRequest, "unknown_owner");
        // Limit raised from 10 to 50 by the spaces extension (arch-delegation.md 6).
        var fiftyOne = Enumerable.Range(0, 51).Select(i => $"CT-AAAA-{i:D4}").ToArray();
        await ShouldBeProblem(await bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-policy",
            new { mode = "owners", owners = fiftyOne }), HttpStatusCode.BadRequest, "invalid_bot_policy");
    }

    // -----------------------------------------------------------------------
    // Bot policy, spaces extension (arch-delegation.md section 6)
    // -----------------------------------------------------------------------

    /// <summary>A space with <paramref name="members"/> and one channel each of them is in.</summary>
    private async Task<(Guid Space, Guid Channel)> SpaceAsync(params Guid[] members)
    {
        var spaceId = Guid.NewGuid();
        var channel = Guid.NewGuid();
        var now = DateTimeOffset.UtcNow;
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        db.Spaces.Add(new Space { SpaceId = spaceId, CreatedBy = members[0], CreatedAt = now, DefaultChannelId = channel });
        db.Groups.Add(new Group
        {
            GroupId = channel, CreatedBy = members[0], CreatedAt = now, SpaceId = spaceId, Visibility = Group.VisibilityOpen,
        });
        foreach (var m in members)
        {
            db.SpaceMembers.Add(new SpaceMember { SpaceId = spaceId, DeviceId = m, JoinedAt = now, Role = SpaceMember.RoleMember });
            db.GroupMembers.Add(new GroupMember { GroupId = channel, DeviceId = m, Role = "member", JoinedAt = now });
        }
        await db.SaveChangesAsync();
        return (spaceId, channel);
    }

    private static List<Guid> Ids(JsonElement body, string name) =>
        body.GetProperty(name).EnumerateArray().Select(e => e.GetGuid()).ToList();

    [Fact]
    public async Task Old_bot_policy_body_behaves_as_before_and_gets_empty_new_lists()
    {
        var bot = await DeviceAsync(isBot: true);
        var owner = await DeviceAsync();
        var handle = await HandleOf(owner);

        var put = await bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-policy", new { mode = "owners", owners = new[] { handle } });

        put.StatusCode.Should().Be(HttpStatusCode.OK);
        var body = await put.Content.ReadFromJsonAsync<JsonElement>();
        body.GetProperty("owners").EnumerateArray().Select(o => o.GetString()).Should().Equal(handle);
        Ids(body, "ownerIds").Should().Equal(owner.Id);
        Ids(body, "spaceIds").Should().BeEmpty();
        Ids(body, "directSpaceIds").Should().BeEmpty();
        Ids(body, "groupIds").Should().BeEmpty();
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        var row = await db.Devices.AsNoTracking().SingleAsync(d => d.DeviceId == bot.Id);
        row.BotInboundOwnerIds.Should().Equal(owner.Id);
        row.BotInboundSpaceIds.Should().BeNull();
        row.BotInboundDirectSpaceIds.Should().BeNull();
        row.BotInboundGroupIds.Should().BeNull();
    }

    [Fact]
    public async Task Bot_policy_round_trips_owner_space_and_group_ids()
    {
        var bot = await DeviceAsync(isBot: true);
        var owner = await DeviceAsync();
        var grantee = await DeviceAsync();
        var handle = await HandleOf(owner);
        var space = await SpaceAsync(owner.Id, bot.Id);
        var group = (await SpaceAsync(grantee.Id, bot.Id)).Channel;

        // A handle and the same identity's id collapse to one owner.
        var put = await bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-policy", new
        {
            mode = "owners", owners = new[] { handle }, ownerIds = new[] { owner.Id, grantee.Id },
            spaceIds = new[] { space.Space }, directSpaceIds = new[] { space.Space, space.Space },
            groupIds = new[] { group },
        });

        put.StatusCode.Should().Be(HttpStatusCode.OK);
        var read = await bot.Http.GetFromJsonAsync<JsonElement>($"/devices/{bot.Id}/bot-policy");
        read.GetProperty("mode").GetString().Should().Be("owners");
        Ids(read, "ownerIds").Should().BeEquivalentTo([owner.Id, grantee.Id]);
        read.GetProperty("owners").EnumerateArray().Should().HaveCount(2);
        Ids(read, "spaceIds").Should().Equal(space.Space);
        Ids(read, "directSpaceIds").Should().Equal(space.Space);
        Ids(read, "groupIds").Should().Equal(group);

        // Mode open keeps no lists: they would be dead metadata.
        (await bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-policy",
            new { mode = "open", spaceIds = new[] { space.Space }, groupIds = new[] { group } }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        var row = await db.Devices.AsNoTracking().SingleAsync(d => d.DeviceId == bot.Id);
        row.BotInboundSpaceIds.Should().BeNull();
        row.BotInboundDirectSpaceIds.Should().BeNull();
        row.BotInboundGroupIds.Should().BeNull();
        Ids(await bot.Http.GetFromJsonAsync<JsonElement>($"/devices/{bot.Id}/bot-policy"), "spaceIds").Should().BeEmpty();
    }

    [Fact]
    public async Task Bot_policy_extension_rejects_unknown_ids_foreign_spaces_and_groups_and_limits()
    {
        var bot = await DeviceAsync(isBot: true);
        var other = await DeviceAsync();
        var foreign = await SpaceAsync(other.Id);
        var own = await SpaceAsync(bot.Id, other.Id);
        var deleted = await SpaceAsync(bot.Id);
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.Spaces.Where(s => s.SpaceId == deleted.Space)
                .ExecuteUpdateAsync(u => u.SetProperty(s => s.DeletedAt, DateTimeOffset.UtcNow));
        }
        Task<HttpResponseMessage> Put(object body) => bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-policy", body);

        await ShouldBeProblem(await Put(new { mode = "owners", ownerIds = new[] { Guid.NewGuid() } }),
            HttpStatusCode.BadRequest, "unknown_owner");
        // Unknown, foreign and deleted spaces all answer not_a_member, so the
        // endpoint cannot be used to probe which spaces exist.
        foreach (var spaceId in new[] { Guid.NewGuid(), foreign.Space, deleted.Space })
        {
            await ShouldBeProblem(await Put(new { mode = "owners", spaceIds = new[] { spaceId } }),
                HttpStatusCode.BadRequest, "not_a_member");
            await ShouldBeProblem(await Put(new { mode = "owners", directSpaceIds = new[] { spaceId } }),
                HttpStatusCode.BadRequest, "not_a_member");
        }
        foreach (var groupId in new[] { Guid.NewGuid(), foreign.Channel })
            await ShouldBeProblem(await Put(new { mode = "owners", groupIds = new[] { groupId } }),
                HttpStatusCode.BadRequest, "not_a_member");

        var many = (int n) => Enumerable.Range(0, n).Select(_ => Guid.NewGuid()).ToArray();
        await ShouldBeProblem(await Put(new { mode = "owners", spaceIds = many(21) }), HttpStatusCode.BadRequest, "invalid_bot_policy");
        await ShouldBeProblem(await Put(new { mode = "owners", directSpaceIds = many(21) }), HttpStatusCode.BadRequest, "invalid_bot_policy");
        await ShouldBeProblem(await Put(new { mode = "owners", groupIds = many(41) }), HttpStatusCode.BadRequest, "invalid_bot_policy");
        // Handles and ids count together against the 50.
        var handles = Enumerable.Range(0, 30).Select(i => $"CT-AAAA-{i:D4}").ToArray();
        await ShouldBeProblem(await Put(new { mode = "owners", owners = handles, ownerIds = many(21) }),
            HttpStatusCode.BadRequest, "invalid_bot_policy");

        // A refused body changed nothing; a valid one is still accepted.
        (await Put(new { mode = "owners", spaceIds = new[] { own.Space }, groupIds = new[] { own.Channel } }))
            .StatusCode.Should().Be(HttpStatusCode.OK);
    }

    [Fact]
    public async Task Only_policy_ids_are_stored_for_a_bot_never_grants_or_scopes()
    {
        // AC-C7: the signed list stays on the bot. The device row has exactly
        // these inbound columns, and unknown body fields are ignored.
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        db.Model.FindEntityType(typeof(Device))!.GetProperties().Select(p => p.Name)
            .Where(n => n.StartsWith("BotInbound", StringComparison.Ordinal))
            .Should().BeEquivalentTo("BotInboundMode", "BotInboundOwnerIds", "BotInboundSpaceIds",
                "BotInboundDirectSpaceIds", "BotInboundGroupIds");
        db.Model.FindEntityType(typeof(Device))!.GetProperties().Select(p => p.Name)
            .Should().NotContain(n => n.Contains("Grant", StringComparison.Ordinal)
                || n.Contains("Scope", StringComparison.Ordinal) || n.Contains("Delegation", StringComparison.Ordinal));

        var bot = await DeviceAsync(isBot: true);
        var put = await PutRawPolicyAsync(bot, """{"mode":"owners","grants":[{"scopes":["chat"]}],"version":3}""");
        put.StatusCode.Should().Be(HttpStatusCode.OK);
        (await put.Content.ReadAsStringAsync()).Should().NotContain("grants").And.NotContain("scopes");
    }

    private static Task<HttpResponseMessage> PutRawPolicyAsync((Guid Id, HttpClient Http) bot, string json) =>
        bot.Http.PutAsync($"/devices/{bot.Id}/bot-policy", new StringContent(json, Encoding.UTF8, "application/json"));

    // -----------------------------------------------------------------------
    // PUT /devices/{id}/bot-run-options, run in GET bot-commands
    // (arch-steering-model.md 2.2)
    // -----------------------------------------------------------------------

    private static Task<HttpResponseMessage> PutRunOptionsAsync(HttpClient http, Guid id, string json) =>
        http.PutAsync($"/devices/{id}/bot-run-options", new StringContent(json, Encoding.UTF8, "application/json"));

    private const string FullRunOptions = """
        {"models":[{"id":"sonnet","label":" Sonnet (fast) "},{"id":"claude-opus-4.5:x","label":"Opus (thorough)"}],
         "efforts":["low","medium","high"],"defaultModel":"sonnet","defaultEffort":"low",
         "steer":"native","stop":true,"data":{"processing":"remote","retention":"session"}}
        """;

    [Fact]
    public async Task Run_options_round_trip_through_get_bot_commands()
    {
        var bot = await DeviceAsync(isBot: true);
        var human = await DeviceAsync();
        // AC-E9: run is null before anything is published.
        var before = await human.Http.GetFromJsonAsync<JsonElement>($"/devices/{bot.Id}/bot-commands");
        before.GetProperty("run").ValueKind.Should().Be(JsonValueKind.Null);

        var put = await PutRunOptionsAsync(bot.Http, bot.Id, FullRunOptions);

        put.StatusCode.Should().Be(HttpStatusCode.OK);
        var stored = await put.Content.ReadFromJsonAsync<JsonElement>();
        stored.GetProperty("models")[0].GetProperty("label").GetString().Should().Be("Sonnet (fast)");
        var run = (await human.Http.GetFromJsonAsync<JsonElement>($"/devices/{bot.Id}/bot-commands")).GetProperty("run");
        run.GetProperty("models").EnumerateArray().Select(m => m.GetProperty("id").GetString())
            .Should().Equal("sonnet", "claude-opus-4.5:x");
        run.GetProperty("efforts").EnumerateArray().Select(e => e.GetString()).Should().Equal("low", "medium", "high");
        run.GetProperty("defaultModel").GetString().Should().Be("sonnet");
        run.GetProperty("defaultEffort").GetString().Should().Be("low");
        run.GetProperty("steer").GetString().Should().Be("native");
        run.GetProperty("stop").GetBoolean().Should().BeTrue();
        run.GetProperty("data").GetProperty("processing").GetString().Should().Be("remote");
        run.GetProperty("data").GetProperty("retention").GetString().Should().Be("session");

        // Steer and stop default to the conservative values when omitted.
        (await PutRunOptionsAsync(bot.Http, bot.Id, """{"models":[{"id":"m","label":"M"}]}"""))
            .StatusCode.Should().Be(HttpStatusCode.OK);
        run = (await human.Http.GetFromJsonAsync<JsonElement>($"/devices/{bot.Id}/bot-commands")).GetProperty("run");
        run.GetProperty("steer").GetString().Should().Be("queue");
        run.GetProperty("stop").GetBoolean().Should().BeFalse();
        run.GetProperty("data").ValueKind.Should().Be(JsonValueKind.Null);
    }

    [Fact]
    public async Task Empty_run_options_clear_them()
    {
        var bot = await DeviceAsync(isBot: true);
        (await PutRunOptionsAsync(bot.Http, bot.Id, FullRunOptions)).StatusCode.Should().Be(HttpStatusCode.OK);

        var clear = await PutRunOptionsAsync(bot.Http, bot.Id, """{"models":[],"efforts":[],"defaultModel":null}""");

        clear.StatusCode.Should().Be(HttpStatusCode.OK);
        (await bot.Http.GetFromJsonAsync<JsonElement>($"/devices/{bot.Id}/bot-commands"))
            .GetProperty("run").ValueKind.Should().Be(JsonValueKind.Null);
        using var scope = Factory.Services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
        (await db.Devices.Where(d => d.DeviceId == bot.Id).Select(d => d.BotRunOptionsJson).SingleAsync()).Should().BeNull();
    }

    [Fact]
    public async Task Run_options_are_self_only_and_bot_only()
    {
        var bot = await DeviceAsync(isBot: true);
        var otherBot = await DeviceAsync(isBot: true);
        var human = await DeviceAsync();

        (await PutRunOptionsAsync(otherBot.Http, bot.Id, FullRunOptions)).StatusCode.Should().Be(HttpStatusCode.Forbidden);
        await ShouldBeProblem(await PutRunOptionsAsync(human.Http, human.Id, FullRunOptions),
            HttpStatusCode.Forbidden, "not_a_bot");
        (await PutRunOptionsAsync(Client, bot.Id, FullRunOptions)).StatusCode.Should().Be(HttpStatusCode.Unauthorized);
        (await bot.Http.GetFromJsonAsync<JsonElement>($"/devices/{bot.Id}/bot-commands"))
            .GetProperty("run").ValueKind.Should().Be(JsonValueKind.Null);

        // A value smuggled onto a human row is never served.
        using (var scope = Factory.Services.CreateScope())
        {
            var db = scope.ServiceProvider.GetRequiredService<AppDbContext>();
            await db.Devices.Where(d => d.DeviceId == human.Id).ExecuteUpdateAsync(s =>
                s.SetProperty(d => d.BotRunOptionsJson, """{"models":[],"efforts":[],"steer":"native","stop":true}"""));
        }
        (await bot.Http.GetFromJsonAsync<JsonElement>($"/devices/{human.Id}/bot-commands"))
            .GetProperty("run").ValueKind.Should().Be(JsonValueKind.Null);
    }

    [Fact]
    public async Task Put_bot_commands_answer_is_unchanged_by_run_options()
    {
        var bot = await DeviceAsync(isBot: true);
        (await PutRunOptionsAsync(bot.Http, bot.Id, FullRunOptions)).StatusCode.Should().Be(HttpStatusCode.OK);

        var put = await PutRawAsync(bot.Http, bot.Id, """{"commands":[{"command":"help","description":"Help"}]}""");

        var body = await put.Content.ReadFromJsonAsync<JsonElement>();
        body.EnumerateObject().Select(p => p.Name).Should().Equal("commands");
    }

    public static TheoryData<string> InvalidRunOptions()
    {
        var data = new TheoryData<string>
        {
            "[]",
            "\"x\"",
            """{"models":{}}""",
            """{"models":[null]}""",
            """{"models":["sonnet"]}""",
            """{"models":[{"label":"x"}]}""",
            """{"models":[{"id":"has space","label":"x"}]}""",
            """{"models":[{"id":"","label":"x"}]}""",
            $$"""{"models":[{"id":"{{new string('a', 65)}}","label":"x"}]}""",
            """{"models":[{"id":"a","label":""}]}""",
            """{"models":[{"id":"a","label":"   "}]}""",
            """{"models":[{"id":"a"}]}""",
            $$"""{"models":[{"id":"a","label":"{{new string('l', 41)}}"}]}""",
            """{"models":[{"id":"a","label":"x"},{"id":"a","label":"y"}]}""",
            """{"efforts":"high"}""",
            """{"efforts":["High"]}""",
            """{"efforts":[1]}""",
            """{"efforts":["low","low"]}""",
            $$"""{"efforts":["{{new string('e', 17)}}"]}""",
            """{"efforts":["a","b","c","d","e","f","g"]}""",
            """{"models":[{"id":"a","label":"x"}],"defaultModel":"b"}""",
            """{"defaultModel":"a"}""",
            """{"models":[{"id":"a","label":"x"}],"defaultModel":1}""",
            """{"efforts":["low"],"defaultEffort":"high"}""",
            """{"steer":"always"}""",
            """{"steer":true}""",
            """{"stop":"yes"}""",
            """{"data":"remote"}""",
            """{"data":{"processing":"cloud","retention":"none"}}""",
            """{"data":{"processing":"local","retention":"forever"}}""",
            """{"data":{"processing":"local"}}""",
        };
        var tooMany = Enumerable.Range(0, 21).Select(i => new { id = $"m{i}", label = "M" });
        data.Add(JsonSerializer.Serialize(new { models = tooMany }));
        return data;
    }

    [Theory]
    [MemberData(nameof(InvalidRunOptions))]
    public async Task Invalid_run_options_are_a_400_problem(string json)
    {
        var bot = await DeviceAsync(isBot: true);

        var response = await PutRunOptionsAsync(bot.Http, bot.Id, json);

        await ShouldBeProblem(response, HttpStatusCode.BadRequest, "invalid_bot_run_options");
    }

    [Fact]
    public async Task Run_option_limits_are_inclusive()
    {
        var bot = await DeviceAsync(isBot: true);
        var models = Enumerable.Range(0, 20).Select(i => new { id = i == 0 ? new string('a', 64) : $"m{i}", label = new string('l', 40) });
        var efforts = new[] { "a", "b", "c", "d", "e", new string('e', 16) };

        var response = await bot.Http.PutAsJsonAsync($"/devices/{bot.Id}/bot-run-options",
            new { models, efforts, defaultEffort = "a", steer = "restart", stop = false, data = new { processing = "unknown", retention = "unknown" } });

        response.StatusCode.Should().Be(HttpStatusCode.OK);
        var run = (await bot.Http.GetFromJsonAsync<JsonElement>($"/devices/{bot.Id}/bot-commands")).GetProperty("run");
        run.GetProperty("models").GetArrayLength().Should().Be(20);
        run.GetProperty("efforts").GetArrayLength().Should().Be(6);
        run.GetProperty("defaultModel").ValueKind.Should().Be(JsonValueKind.Null);
    }
}


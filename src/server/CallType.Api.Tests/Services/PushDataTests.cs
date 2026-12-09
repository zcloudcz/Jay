// ---------------------------------------------------------------------------
// PushDataTests.cs - C# PushData against the shared push vectors
// ---------------------------------------------------------------------------
// arch-private-push.md 3.2: the API server's encryption of "d" and its
// collapse value must match calltype_protocol test/vectors/push_seal_v1.json
// byte for byte, so the Dart, Swift and Kotlin decoders read what this
// server writes. Pure unit test, no Docker.
// ---------------------------------------------------------------------------

using System.Text.Json;
using FluentAssertions;
using CallType.Api.Services;

namespace CallType.Api.Tests.Services;

public class PushDataTests
{
    private static readonly JsonElement Vectors = LoadVectors();

    private static JsonElement LoadVectors()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null && !File.Exists(Path.Combine(dir.FullName, "CallType.sln"))) dir = dir.Parent;
        dir.Should().NotBeNull("the tests run inside the repository");
        var path = Path.Combine(dir!.FullName, "src", "client", "calltype_protocol", "test", "vectors",
            "push_seal_v1.json");
        return JsonDocument.Parse(File.ReadAllText(path)).RootElement;
    }

    private static byte[] B64(string value) => PushSeal.DecodeBase64Url(value)!;

    [Theory]
    [InlineData("message")]
    [InlineData("call")]
    public void Encrypt_reproduces_the_vector(string name)
    {
        var data = Vectors.GetProperty("pushData");
        var key = B64(data.GetProperty("pushKey").GetString()!);
        var v = data.GetProperty(name);
        using var plain = JsonDocument.Parse(v.GetProperty("plaintext").GetString()!);
        var root = plain.RootElement;
        var callId = root.TryGetProperty("callId", out var c) ? c.GetString() : null;

        var d = PushData.Encrypt(key, root.GetProperty("type").GetString()!,
            root.GetProperty("conversationId").GetString()!, callId, B64(v.GetProperty("nonce").GetString()!));

        d.Should().Be(v.GetProperty("d").GetString());
        PushData.Decrypt(key, d).Should().Be(v.GetProperty("plaintext").GetString());
    }

    [Fact]
    public void Collapse_reproduces_the_vector_per_device_and_conversation()
    {
        var c = Vectors.GetProperty("collapse");
        var keyA = B64(c.GetProperty("pushKeyA").GetString()!);
        var keyB = B64(c.GetProperty("pushKeyB").GetString()!);
        var conversations = c.GetProperty("conversations").EnumerateArray().Select(e => e.GetString()!).ToList();

        conversations.Select(conv => PushData.Collapse(keyA, conv))
            .Should().Equal(c.GetProperty("a").EnumerateArray().Select(e => e.GetString()));
        conversations.Select(conv => PushData.Collapse(keyB, conv))
            .Should().Equal(c.GetProperty("b").EnumerateArray().Select(e => e.GetString()));
    }

    [Fact]
    public void Fresh_nonces_make_every_d_different_and_a_wrong_key_does_not_open_it()
    {
        var key = new byte[32];
        key[0] = 7;
        var first = PushData.Encrypt(key, "message", "conv", null);
        var second = PushData.Encrypt(key, "message", "conv", null);

        first.Should().NotBe(second);
        first.Should().NotContain("=", "base64url without padding");
        PushData.Decrypt(new byte[32], first).Should().BeNull();
        PushData.Decrypt(key, first + "x").Should().BeNull();
    }

    [Theory]
    [InlineData("Message", "c")]
    [InlineData("message", "")]
    public void Encrypt_refuses_values_outside_the_contract(string type, string conversationId)
    {
        var act = () => PushData.Encrypt(new byte[32], type, conversationId, null);
        act.Should().Throw<ArgumentException>();
    }
}

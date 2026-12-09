// ---------------------------------------------------------------------------
// PushData.cs - The encrypted "d" value and the collapse value of a push
// ---------------------------------------------------------------------------
// Contract: arch-private-push.md section 3.2. The API server encrypts the
// routing data of a push ({type, conversationId, callId?, v}) with the
// per-device pushKey the device registered, so neither the push gateway nor
// Apple/Google see a conversation id. The collapse value is an HMAC of the
// conversation id under the same key: stable per device and conversation
// (notifications of one chat still replace each other), different on every
// device (nobody can link two devices of one conversation).
// Both reproduce calltype_protocol test/vectors/push_seal_v1.json byte for
// byte (PushDataTests), so the Dart, Swift and Kotlin decoders agree.
// ---------------------------------------------------------------------------

using System.Buffers.Text;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace CallType.Api.Services;

public static partial class PushData
{
    public const int KeyLength = 32;
    private const int NonceLength = 12;
    private const int TagLength = 16;
    private const int MaxIdLength = 64;
    private static readonly byte[] Aad = "CallType-PushData-v1"u8.ToArray();
    private static readonly byte[] CollapsePrefix = "collapse|"u8.ToArray();

    // Same escaping as Dart's jsonEncode for the characters ids contain, so a
    // C# encryption with a fixed nonce reproduces the Dart vector.
    private static readonly JsonWriterOptions Writer = new() { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };

    /// <summary>
    /// base64url (no padding) of nonce || AES-256-GCM(pushKey, plaintext, aad) || tag.
    /// <paramref name="nonceForVectors"/> exists ONLY for the vector test.
    /// </summary>
    public static string Encrypt(ReadOnlySpan<byte> pushKey, string type, string conversationId, string? callId,
        byte[]? nonceForVectors = null)
    {
        if (pushKey.Length != KeyLength) throw new ArgumentException("pushKey must be 32 bytes", nameof(pushKey));
        if (!TypeShape().IsMatch(type)) throw new ArgumentException("bad push type", nameof(type));
        if (conversationId.Length is 0 or > MaxIdLength)
            throw new ArgumentException("bad conversation id", nameof(conversationId));
        if (callId is { Length: 0 or > MaxIdLength }) throw new ArgumentException("bad call id", nameof(callId));

        var plaintext = Plaintext(type, conversationId, callId);
        var nonce = nonceForVectors ?? RandomNumberGenerator.GetBytes(NonceLength);
        if (nonce.Length != NonceLength) throw new ArgumentException("nonce must be 12 bytes", nameof(nonceForVectors));
        var cipher = new byte[plaintext.Length];
        var tag = new byte[TagLength];
        using (var aes = new AesGcm(pushKey, TagLength))
            aes.Encrypt(nonce, plaintext, cipher, tag, Aad);
        return Base64Url.EncodeToString([.. nonce, .. cipher, .. tag]);
    }

    /// <summary>The plaintext JSON of <paramref name="d"/>, or null when it does not open (tests, tooling).</summary>
    public static string? Decrypt(ReadOnlySpan<byte> pushKey, string d)
    {
        if (pushKey.Length != KeyLength || PushSeal.DecodeBase64Url(d) is not { } bytes
            || bytes.Length < NonceLength + TagLength)
            return null;
        var cipher = bytes.AsSpan(NonceLength, bytes.Length - NonceLength - TagLength);
        var plain = new byte[cipher.Length];
        try
        {
            using var aes = new AesGcm(pushKey, TagLength);
            aes.Decrypt(bytes.AsSpan(0, NonceLength), cipher, bytes.AsSpan(bytes.Length - TagLength), plain, Aad);
            return Encoding.UTF8.GetString(plain);
        }
        catch (CryptographicException)
        {
            return null;
        }
    }

    /// <summary>Lower-case hex of the first 16 bytes of HMAC-SHA256(pushKey, "collapse|" || conversationId).</summary>
    public static string Collapse(ReadOnlySpan<byte> pushKey, string conversationId)
    {
        if (pushKey.Length != KeyLength) throw new ArgumentException("pushKey must be 32 bytes", nameof(pushKey));
        byte[] message = [.. CollapsePrefix, .. Encoding.UTF8.GetBytes(conversationId)];
        return Convert.ToHexStringLower(HMACSHA256.HashData(pushKey, message).AsSpan(0, 16));
    }

    // Key order fixed by the contract: type, conversationId, callId (only
    // when present), v.
    private static byte[] Plaintext(string type, string conversationId, string? callId)
    {
        using var stream = new MemoryStream();
        using (var w = new Utf8JsonWriter(stream, Writer))
        {
            w.WriteStartObject();
            w.WriteString("type", type);
            w.WriteString("conversationId", conversationId);
            if (callId is not null) w.WriteString("callId", callId);
            w.WriteNumber("v", 1);
            w.WriteEndObject();
        }
        return stream.ToArray();
    }

    [GeneratedRegex("^[a-z_]{1,32}$")]
    private static partial Regex TypeShape();
}

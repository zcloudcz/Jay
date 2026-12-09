// ---------------------------------------------------------------------------
// PushSeal.cs - Sealed provider tokens (private push, C# mirror of Dart)
// ---------------------------------------------------------------------------
// The device seals its provider token to the push gateway's pinned X25519
// key; the API server stores only the sealed blob and the gateway opens it
// here without ever learning who the device is. Contract and byte layout:
// docs/superpowers/specs/2026-12-09-spaces/arch-private-push.md section 3.1
// and docs/protocol/crypto.md "Private push". The Dart original is
// calltype_protocol lib/crypto/push_seal.dart; both must reproduce
// calltype_protocol/test/vectors/push_seal_v1.json (PushSealVectorTests).
//
//   sealed = keyId(8) || eph.public(32) || nonce(12) || AES-256-GCM(key, nonce, plaintext) || tag(16)
//   key    = HKDF-SHA256(X25519(eph, gw), salt = eph.public || gwPub, info = "CallType-PushSeal-v1", 32)
// ---------------------------------------------------------------------------

using System.Buffers.Text;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using Org.BouncyCastle.Math.EC.Rfc7748;

namespace CallType.Push;

/// <summary>Why a sealed token was refused. Reason codes match the Dart PushSealException.</summary>
public sealed class PushSealException(string reason) : Exception("Push seal refused: " + reason)
{
    /// <summary><c>bad_key</c>, <c>bad_format</c>, <c>unknown_key</c>, <c>decrypt</c>, <c>bad_padding</c>, <c>bad_plaintext</c>, <c>too_long</c>.</summary>
    public string Reason { get; } = reason;
}

/// <summary>What a sealed token carries: platform <c>p</c>, token <c>t</c>, <c>env</c> and <c>app</c>.</summary>
public sealed record PushSealedToken(string Platform, string Token, string Environment, string App)
{
    /// <summary>Never print the token: records generate a ToString with every field.</summary>
    public override string ToString() => $"PushSealedToken {{ Platform = {Platform}, Environment = {Environment} }}";
}

/// <summary>A gateway X25519 key pair (the private key is the 32-byte RFC 7748 scalar).</summary>
public sealed class PushSealKeyPair
{
    private readonly byte[] _private;

    private PushSealKeyPair(byte[] privateKey)
    {
        _private = privateKey;
        PublicKey = new byte[X25519.PointSize];
        X25519.GeneratePublicKey(_private, 0, PublicKey, 0);
        KeyIdBytes = SHA256.HashData(PublicKey)[..PushSeal.KeyIdLength];
    }

    public byte[] PublicKey { get; }

    internal byte[] KeyIdBytes { get; }

    /// <summary>The 16-character hex key id.</summary>
    public string KeyId => Convert.ToHexStringLower(KeyIdBytes);

    /// <summary>From the configured base64url private key (with or without padding).</summary>
    public static PushSealKeyPair FromPrivateKey(string base64Url)
    {
        var bytes = PushSeal.DecodeBase64Url(base64Url);
        if (bytes is not { Length: X25519.ScalarSize }) throw new PushSealException("bad_key");
        return new PushSealKeyPair(bytes);
    }

    public static PushSealKeyPair FromPrivateKey(byte[] privateKey)
    {
        if (privateKey.Length != X25519.ScalarSize) throw new PushSealException("bad_key");
        return new PushSealKeyPair((byte[])privateKey.Clone());
    }

    public static PushSealKeyPair Generate() => new(RandomNumberGenerator.GetBytes(X25519.ScalarSize));

    /// <summary>X25519 agreement; refuses the all-zero result of a low-order point.</summary>
    internal byte[] Agree(ReadOnlySpan<byte> peerPublic)
    {
        var shared = new byte[X25519.PointSize];
        if (!X25519.CalculateAgreement(_private, 0, peerPublic.ToArray(), 0, shared, 0))
            throw new PushSealException("bad_key");
        return shared;
    }
}

public static class PushSeal
{
    public const int KeyIdLength = 8;
    public const int TokenPadded = 512;
    public const int WebPushPadded = 2560;
    public const int MaxSealedLength = 4096;

    public static readonly string[] Platforms = ["fcm", "apns", "apns-voip", "webpush"];
    public static readonly string[] Environments = ["prod", "sandbox"];

    private const int PointLength = 32;
    private const int NonceLength = 12;
    private const int TagLength = 16;
    private const int HeaderLength = KeyIdLength + PointLength + NonceLength;
    private static readonly byte[] SealInfo = "CallType-PushSeal-v1"u8.ToArray();

    // Same escaping as Dart's jsonEncode for the characters tokens contain
    // (quotes and backslashes escaped, everything else as UTF-8), so a C#
    // seal reproduces the Dart vectors byte for byte.
    private static readonly JsonWriterOptions PlaintextWriter = new()
    {
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    /// <summary>Key id of a gateway public key: hex of the first 8 bytes of SHA-256.</summary>
    public static string KeyId(ReadOnlySpan<byte> gatewayPublicKey)
    {
        if (gatewayPublicKey.Length != PointLength) throw new PushSealException("bad_key");
        return Convert.ToHexStringLower(SHA256.HashData(gatewayPublicKey)[..KeyIdLength]);
    }

    public static int PaddedSize(string platform) => platform == "webpush" ? WebPushPadded : TokenPadded;

    /// <summary>
    /// Opens a sealed token. <paramref name="keys"/> holds the current and
    /// optionally the previous gateway key: the key id in the blob selects
    /// one (rotation, spec section 5). Throws <see cref="PushSealException"/>;
    /// checks the key id, the AEAD, the exact padded size for the platform,
    /// <c>v</c>, known <c>p</c> and <c>env</c>, a non-empty token and app, and
    /// that <c>pad</c> is only ASCII <c>0</c>. The exception never contains
    /// any part of the input.
    /// </summary>
    public static PushSealedToken Open(string sealedToken, IReadOnlyList<PushSealKeyPair> keys)
    {
        if (sealedToken.Length > MaxSealedLength) throw new PushSealException("bad_format");
        var bytes = DecodeBase64Url(sealedToken) ?? throw new PushSealException("bad_format");
        if (bytes.Length != HeaderLength + TokenPadded + TagLength &&
            bytes.Length != HeaderLength + WebPushPadded + TagLength)
            throw new PushSealException("bad_format");
        var keyId = bytes[..KeyIdLength];
        var ephPublic = bytes.AsSpan(KeyIdLength, PointLength);
        var nonce = bytes.AsSpan(KeyIdLength + PointLength, NonceLength);
        var pair = keys.FirstOrDefault(k => CryptographicOperations.FixedTimeEquals(k.KeyIdBytes, keyId))
                   ?? throw new PushSealException("unknown_key");

        var key = SealKey(pair.Agree(ephPublic), ephPublic, pair.PublicKey);
        var cipher = bytes.AsSpan(HeaderLength, bytes.Length - HeaderLength - TagLength);
        var plaintext = new byte[cipher.Length];
        try
        {
            using var aes = new AesGcm(key, TagLength);
            aes.Decrypt(nonce, cipher, bytes.AsSpan(bytes.Length - TagLength), plaintext);
        }
        catch (AuthenticationTagMismatchException)
        {
            throw new PushSealException("decrypt");
        }
        finally
        {
            CryptographicOperations.ZeroMemory(key);
        }
        return ParsePlaintext(plaintext);
    }

    private static PushSealedToken ParsePlaintext(byte[] plaintext)
    {
        string? platform, token, env, app, pad;
        try
        {
            using var doc = JsonDocument.Parse(plaintext);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object ||
                !root.TryGetProperty("v", out var v) || v.ValueKind != JsonValueKind.Number ||
                !v.TryGetInt32(out var version) || version != 1)
                throw new PushSealException("bad_plaintext");
            platform = StringOrNull(root, "p");
            token = StringOrNull(root, "t");
            env = StringOrNull(root, "env");
            app = StringOrNull(root, "app");
            pad = StringOrNull(root, "pad");
        }
        catch (JsonException)
        {
            throw new PushSealException("bad_plaintext");
        }
        if (platform is null || !Platforms.Contains(platform) || env is null || !Environments.Contains(env) ||
            string.IsNullOrEmpty(token) || string.IsNullOrEmpty(app) || pad is null)
            throw new PushSealException("bad_plaintext");
        if (plaintext.Length != PaddedSize(platform) || pad.Any(c => c != '0'))
            throw new PushSealException("bad_padding");
        return new PushSealedToken(platform, token, env, app);
    }

    private static string? StringOrNull(JsonElement root, string name) =>
        root.TryGetProperty(name, out var e) && e.ValueKind == JsonValueKind.String ? e.GetString() : null;

    /// <summary>
    /// Seals a token to <paramref name="gatewayPublicKey"/>. Devices seal in
    /// Dart; this C# twin exists for tests and tooling (gateway tests build
    /// tokens for any app tuple, the vector test proves both sides agree).
    /// The two optional arguments are ONLY for deterministic vectors.
    /// </summary>
    public static string Seal(ReadOnlySpan<byte> gatewayPublicKey, PushSealedToken token,
        byte[]? ephemeralSeedForVectors = null, byte[]? nonceForVectors = null)
    {
        if (gatewayPublicKey.Length != PointLength) throw new PushSealException("bad_key");
        if (!Platforms.Contains(token.Platform) || !Environments.Contains(token.Environment))
            throw new PushSealException("bad_plaintext");
        var plaintext = Plaintext(token);
        var eph = ephemeralSeedForVectors is null
            ? PushSealKeyPair.Generate()
            : PushSealKeyPair.FromPrivateKey(ephemeralSeedForVectors);
        var gwPublic = gatewayPublicKey.ToArray();
        var key = SealKey(eph.Agree(gwPublic), eph.PublicKey, gwPublic);
        var nonce = nonceForVectors ?? RandomNumberGenerator.GetBytes(NonceLength);
        if (nonce.Length != NonceLength) throw new PushSealException("bad_format");
        var cipher = new byte[plaintext.Length];
        var tag = new byte[TagLength];
        using (var aes = new AesGcm(key, TagLength))
            aes.Encrypt(nonce, plaintext, cipher, tag);
        CryptographicOperations.ZeroMemory(key);
        byte[] sealedBytes =
            [.. SHA256.HashData(gwPublic)[..KeyIdLength], .. eph.PublicKey, .. nonce, .. cipher, .. tag];
        return Base64Url.EncodeToString(sealedBytes);
    }

    private static byte[] Plaintext(PushSealedToken t)
    {
        var size = PaddedSize(t.Platform);
        var baseLength = Json(t, "").Length;
        if (baseLength > size) throw new PushSealException("too_long");
        var bytes = Json(t, new string('0', size - baseLength));
        // Only reachable if the encoder escaped differently than counted.
        if (bytes.Length != size) throw new PushSealException("too_long");
        return bytes;
    }

    private static byte[] Json(PushSealedToken t, string pad)
    {
        using var stream = new MemoryStream();
        using (var w = new Utf8JsonWriter(stream, PlaintextWriter))
        {
            w.WriteStartObject();
            w.WriteNumber("v", 1);
            w.WriteString("p", t.Platform);
            w.WriteString("t", t.Token);
            w.WriteString("env", t.Environment);
            w.WriteString("app", t.App);
            w.WriteString("pad", pad);
            w.WriteEndObject();
        }
        return stream.ToArray();
    }

    private static byte[] SealKey(byte[] shared, ReadOnlySpan<byte> ephPublic, ReadOnlySpan<byte> gwPublic)
    {
        byte[] salt = [.. ephPublic, .. gwPublic];
        var key = HKDF.DeriveKey(HashAlgorithmName.SHA256, shared, 32, salt, SealInfo);
        CryptographicOperations.ZeroMemory(shared);
        return key;
    }

    /// <summary>Base64url with or without padding; null when malformed.</summary>
    public static byte[]? DecodeBase64Url(string value)
    {
        var trimmed = value.TrimEnd('=');
        if (trimmed.Length % 4 == 1) return null;
        try { return Base64Url.DecodeFromChars(trimmed); }
        catch (FormatException) { return null; }
    }
}

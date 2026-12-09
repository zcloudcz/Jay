// ---------------------------------------------------------------------------
// PublicAddressPolicy.cs - Web Push endpoints may only reach the internet
// ---------------------------------------------------------------------------
// A Web Push subscription is a URL chosen by whoever sealed it. Without a
// check the gateway would POST to any address it can reach, including its
// own network (SSRF). Two layers (spec section 5): the host must be in the
// Gateway:WebPushHosts suffix list and must not resolve to a private or
// loopback address (checked before sending, through IHostAddressResolver so
// tests control DNS), and the production HTTP handler re-checks the address
// it actually connects to, which also closes the DNS rebinding gap between
// the check and the connect.
// ---------------------------------------------------------------------------

using System.Net;
using System.Net.Sockets;

namespace CallType.PushGateway;

/// <summary>DNS lookup, replaceable in tests.</summary>
public interface IHostAddressResolver
{
    Task<IPAddress[]> ResolveAsync(string host, CancellationToken ct);
}

public sealed class DnsHostAddressResolver : IHostAddressResolver
{
    public Task<IPAddress[]> ResolveAsync(string host, CancellationToken ct) => Dns.GetHostAddressesAsync(host, ct);
}

public static class PublicAddressPolicy
{
    /// <summary>True for every address a push service on the internet can never have.</summary>
    public static bool IsNonPublic(IPAddress address)
    {
        if (address.IsIPv4MappedToIPv6) address = address.MapToIPv4();
        if (IPAddress.IsLoopback(address)) return true;
        if (address.AddressFamily == AddressFamily.InterNetwork)
        {
            var b = address.GetAddressBytes();
            return b[0] switch
            {
                0 => true, // "this network"
                10 => true, // RFC 1918
                100 => b[1] >= 64 && b[1] <= 127, // CGNAT 100.64/10
                127 => true,
                169 => b[1] == 254, // link local, cloud metadata (169.254.169.254)
                172 => b[1] >= 16 && b[1] <= 31, // RFC 1918
                192 => (b[1] == 168) || (b[1] == 0 && (b[2] == 0 || b[2] == 2)), // RFC 1918, IETF, TEST-NET-1
                198 => b[1] is 18 or 19 || (b[1] == 51 && b[2] == 100), // benchmarking, TEST-NET-2
                203 => b[1] == 0 && b[2] == 113, // TEST-NET-3
                >= 224 => true, // multicast, reserved, broadcast
                _ => false,
            };
        }
        if (address.AddressFamily == AddressFamily.InterNetworkV6)
        {
            if (address.Equals(IPAddress.IPv6None) || address.Equals(IPAddress.IPv6Any)) return true;
            if (address.IsIPv6LinkLocal || address.IsIPv6SiteLocal || address.IsIPv6Multicast) return true;
            var b = address.GetAddressBytes();
            if ((b[0] & 0xFE) == 0xFC) return true; // unique local fc00::/7
            // NAT64 (64:ff9b::/96) and 6to4 (2002::/16) embed an IPv4 address
            // that may be private; refusing them costs no real push service.
            if (b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B) return true;
            if (b[0] == 0x20 && b[1] == 0x02) return true;
            return false;
        }
        return true;
    }

    /// <summary>
    /// ConnectCallback for the production Web Push handler: resolves, refuses
    /// non-public addresses, connects to the first public one.
    /// </summary>
    public static async ValueTask<Stream> ConnectPublicOnlyAsync(SocketsHttpConnectionContext context,
        CancellationToken ct)
    {
        var addresses = await Dns.GetHostAddressesAsync(context.DnsEndPoint.Host, ct);
        if (addresses.Length == 0 || addresses.Any(IsNonPublic))
            // No host name in the message: exception text must not identify a subscription.
            throw new HttpRequestException("Push endpoint resolves to a non-public address.");
        var socket = new Socket(SocketType.Stream, ProtocolType.Tcp) { NoDelay = true };
        try
        {
            await socket.ConnectAsync(addresses, context.DnsEndPoint.Port, ct);
            return new NetworkStream(socket, ownsSocket: true);
        }
        catch
        {
            socket.Dispose();
            throw;
        }
    }
}

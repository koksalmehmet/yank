// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text;

namespace Yank.Core;

public static class LanKey
{
    public const string ServiceType = "_yank._tcp";
    public const string InstancePrefix = "Yank";
    public const int InstanceSuffixBytes = 3;
    public const int WindowSeconds = 600;
    public const int TokenBytes = 16;
    public const int MaxFrameBytes = 65536;
    public const int FrameHeaderBytes = 4;
    public const int ProtocolVersion = 1;

    private const string KeyLabel = "yank-lan-v1";
    private const string AckLabel = "ack";

    public static byte[] Derive(ReadOnlySpan<byte> dataKey, ReadOnlySpan<byte> computerDeviceId)
    {
        var info = SyncCrypto.Concat(Encoding.ASCII.GetBytes(KeyLabel), computerDeviceId.ToArray());
        var prk = SyncCrypto.Extract(ReadOnlySpan<byte>.Empty, dataKey);
        return SyncCrypto.Expand(prk, info, SyncCrypto.KeySize);
    }

    public static long WindowOf(long unixSeconds) => unixSeconds / WindowSeconds;

    public static string Token(ReadOnlySpan<byte> lanKey, long window)
    {
        var mac = HMACSHA256.HashData(lanKey, SyncCrypto.U64((ulong)window));
        return SyncCrypto.Base64Url(mac.AsSpan(0, TokenBytes));
    }

    public static byte[] Ack(ReadOnlySpan<byte> lanKey, ReadOnlySpan<byte> recordId) =>
        HMACSHA256.HashData(lanKey, SyncCrypto.Concat(Encoding.ASCII.GetBytes(AckLabel), recordId.ToArray()));
}

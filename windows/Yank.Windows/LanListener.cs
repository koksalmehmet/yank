// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using Windows.Networking;
using Windows.Networking.Connectivity;
using Windows.Networking.ServiceDiscovery.Dnssd;
using Windows.Networking.Sockets;
using Windows.Storage.Streams;

namespace Yank.Windows;

internal sealed record LanIdentity(AccountKeys Keys, byte[] DeviceId);

internal sealed class LanListener : IDisposable
{
    private const int MaxConnections = 4;
    private const int MaxFramesPerMinute = 30;
    private const int RateWindowSeconds = 60;
    private const int ReadTimeoutMilliseconds = 2000;
    private const int WriteTimeoutMilliseconds = 2000;
    private const int RetrySeconds = 30;
    private const int WindowMarginSeconds = 1;
    private const string LocalSuffix = ".local";
    private const string VersionAttribute = "v";
    private const string TokenAttribute = "t";
    private const string AnyPort = "";
    private const byte UniqueLocalMask = 0xFE;
    private const byte UniqueLocalPrefix = 0xFC;
    private const byte PrivateTenBlock = 10;
    private const byte PrivateOneSevenTwoBlock = 172;
    private const byte PrivateOneSevenTwoLow = 16;
    private const byte PrivateOneSevenTwoHigh = 31;
    private const byte PrivateOneNineTwoBlock = 192;
    private const byte PrivateOneNineTwoSecond = 168;
    private const byte LinkLocalBlock = 169;
    private const byte LinkLocalSecond = 254;

    private readonly Func<Notice, Task<bool>> _accept;
    private readonly Action<string, Exception> _log;
    private readonly string _instanceName = LanKey.InstancePrefix + Convert.ToHexString(SyncCrypto.Random(LanKey.InstanceSuffixBytes)).ToLowerInvariant();
    private readonly object _gate = new();
    private readonly Dictionary<string, Queue<long>> _frames = new(StringComparer.Ordinal);
    private CancellationTokenSource? _run;
    private int _open;
    private bool _disposed;

    public LanListener(Func<Notice, Task<bool>> accept, Action<string, Exception> log)
    {
        _accept = accept;
        _log = log;
    }

    public void Start(LanIdentity identity)
    {
        lock (_gate)
        {
            if (_disposed)
            {
                return;
            }

            _run?.Cancel();
            _run?.Dispose();
            var run = new CancellationTokenSource();
            _run = run;
            _ = Task.Run(() => RunAsync(identity, run.Token));
        }
    }

    public void Stop()
    {
        lock (_gate)
        {
            _run?.Cancel();
            _run?.Dispose();
            _run = null;
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            _disposed = true;
        }

        Stop();
    }

    private async Task RunAsync(LanIdentity identity, CancellationToken token)
    {
        var lanKey = LanKey.Derive(identity.Keys.DataKey, identity.DeviceId);
        while (!token.IsCancellationRequested)
        {
            var now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            var window = LanKey.WindowOf(now);
            StreamSocketListener? listener = null;
            var wait = RetrySeconds;
            try
            {
                listener = await AdvertiseAsync(identity, lanKey, window, token).ConfigureAwait(false);
                wait = (int)(((window + 1) * LanKey.WindowSeconds) - now) + WindowMarginSeconds;
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch (Exception ex)
            {
                _log("Lan", ex);
            }

            try
            {
                await Task.Delay(TimeSpan.FromSeconds(wait), token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            finally
            {
                listener?.Dispose();
            }
        }
    }

    private async Task<StreamSocketListener> AdvertiseAsync(LanIdentity identity, byte[] lanKey, long window, CancellationToken token)
    {
        var listener = new StreamSocketListener();
        try
        {
            listener.ConnectionReceived += (sender, args) =>
            {
                _ = HandleAsync(args.Socket, identity, lanKey, token);
            };
            await listener.BindServiceNameAsync(AnyPort).AsTask(token).ConfigureAwait(false);
            var port = ushort.Parse(listener.Information.LocalPort, CultureInfo.InvariantCulture);
            var service = new DnssdServiceInstance(_instanceName + "." + LanKey.ServiceType + LocalSuffix, LocalHostName(), port);
            service.TextAttributes[VersionAttribute] = LanKey.ProtocolVersion.ToString(CultureInfo.InvariantCulture);
            service.TextAttributes[TokenAttribute] = LanKey.Token(lanKey, window);
            var result = await service.RegisterStreamSocketListenerAsync(listener).AsTask(token).ConfigureAwait(false);
            if (result.Status != DnssdRegistrationStatus.Success)
            {
                throw new InvalidOperationException("The local network did not accept Yank's service (" + result.Status + ").");
            }

            return listener;
        }
        catch
        {
            listener.Dispose();
            throw;
        }
    }

    private static HostName LocalHostName() =>
        NetworkInformation.GetHostNames().FirstOrDefault(static name => name.CanonicalName.EndsWith(LocalSuffix, StringComparison.OrdinalIgnoreCase))
        ?? new HostName(Environment.MachineName + LocalSuffix);

    private async Task HandleAsync(StreamSocket socket, LanIdentity identity, byte[] lanKey, CancellationToken token)
    {
        if (Interlocked.Increment(ref _open) > MaxConnections)
        {
            Interlocked.Decrement(ref _open);
            socket.Dispose();
            return;
        }

        try
        {
            using (socket)
            {
                if (!SourceMayDeliver(socket))
                {
                    return;
                }

                using var reading = CancellationTokenSource.CreateLinkedTokenSource(token);
                reading.CancelAfter(ReadTimeoutMilliseconds);
                if (await ReadFrameAsync(socket, reading.Token).ConfigureAwait(false) is not { } body
                    || !TryOpen(body, identity, out var notice, out var recordId)
                    || !await _accept(notice).ConfigureAwait(false))
                {
                    return;
                }

                using var writing = CancellationTokenSource.CreateLinkedTokenSource(token);
                writing.CancelAfter(WriteTimeoutMilliseconds);
                await WriteAckAsync(socket, LanKey.Ack(lanKey, recordId), writing.Token).ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            _log("Lan", ex);
        }
        finally
        {
            Interlocked.Decrement(ref _open);
        }
    }

    private bool SourceMayDeliver(StreamSocket socket)
    {
        var address = AddressOf(socket.Information.RemoteAddress);
        if (address is null || !IsLocalNetwork(address))
        {
            return false;
        }

        var key = address.ToString();
        var now = Environment.TickCount64;
        var cutoff = now - (RateWindowSeconds * 1000L);
        lock (_frames)
        {
            foreach (var pair in _frames.ToArray())
            {
                while (pair.Value.Count > 0 && pair.Value.Peek() <= cutoff)
                {
                    pair.Value.Dequeue();
                }

                if (pair.Value.Count == 0)
                {
                    _frames.Remove(pair.Key);
                }
            }

            if (!_frames.TryGetValue(key, out var times))
            {
                times = new Queue<long>();
                _frames[key] = times;
            }

            if (times.Count >= MaxFramesPerMinute)
            {
                return false;
            }

            times.Enqueue(now);
            return true;
        }
    }

    private static IPAddress? AddressOf(HostName? host)
    {
        var text = host?.CanonicalName;
        if (string.IsNullOrEmpty(text))
        {
            return null;
        }

        var scope = text.IndexOf('%', StringComparison.Ordinal);
        if (scope >= 0)
        {
            text = text[..scope];
        }

        if (!IPAddress.TryParse(text, out var address))
        {
            return null;
        }

        return address.IsIPv4MappedToIPv6 ? address.MapToIPv4() : address;
    }

    private static bool IsLocalNetwork(IPAddress address)
    {
        if (IPAddress.IsLoopback(address))
        {
            return true;
        }

        var bytes = address.GetAddressBytes();
        if (address.AddressFamily == AddressFamily.InterNetworkV6)
        {
            return address.IsIPv6LinkLocal || (bytes[0] & UniqueLocalMask) == UniqueLocalPrefix;
        }

        return bytes[0] == PrivateTenBlock
            || (bytes[0] == PrivateOneSevenTwoBlock && bytes[1] >= PrivateOneSevenTwoLow && bytes[1] <= PrivateOneSevenTwoHigh)
            || (bytes[0] == PrivateOneNineTwoBlock && bytes[1] == PrivateOneNineTwoSecond)
            || (bytes[0] == LinkLocalBlock && bytes[1] == LinkLocalSecond);
    }

    private static async Task<byte[]?> ReadFrameAsync(StreamSocket socket, CancellationToken token)
    {
        var reader = new DataReader(socket.InputStream) { ByteOrder = ByteOrder.BigEndian };
        try
        {
            if (await reader.LoadAsync(LanKey.FrameHeaderBytes).AsTask(token).ConfigureAwait(false) < LanKey.FrameHeaderBytes)
            {
                return null;
            }

            var length = reader.ReadUInt32();
            if (length == 0 || length > LanKey.MaxFrameBytes)
            {
                return null;
            }

            if (await reader.LoadAsync(length).AsTask(token).ConfigureAwait(false) < length)
            {
                return null;
            }

            var body = new byte[length];
            reader.ReadBytes(body);
            return body;
        }
        finally
        {
            reader.DetachStream();
            reader.Dispose();
        }
    }

    private static async Task WriteAckAsync(StreamSocket socket, byte[] ack, CancellationToken token)
    {
        var writer = new DataWriter(socket.OutputStream);
        try
        {
            writer.WriteBytes(ack);
            await writer.StoreAsync().AsTask(token).ConfigureAwait(false);
            await writer.FlushAsync().AsTask(token).ConfigureAwait(false);
        }
        finally
        {
            writer.DetachStream();
            writer.Dispose();
        }
    }

    private static bool TryOpen(byte[] body, LanIdentity identity, out Notice notice, out byte[] recordId)
    {
        notice = null!;
        recordId = [];
        try
        {
            if (JsonNode.Parse(body) is not JsonObject frame
                || frame["v"]?.GetValue<int>() != LanKey.ProtocolVersion
                || frame["id"]?.GetValue<string>() is not { } id
                || id.Length != SyncCrypto.IdSize * 2
                || frame["salt"]?.GetValue<string>() is not { } saltText
                || frame["ciphertext"]?.GetValue<string>() is not { } cipherText)
            {
                return false;
            }

            var salt = SyncCrypto.FromBase64Url(saltText);
            if (salt.Length != SyncCrypto.KeySize)
            {
                return false;
            }

            var idBytes = SyncCrypto.FromHex(id);
            var plain = Sealing.OpenRecord(identity.Keys, ClipSync.Notices, idBytes, salt, SyncCrypto.FromBase64Url(cipherText));
            var envelope = SyncRecordEnvelope.Decode(plain);
            if (Notice.IsDeleted(envelope.Item) || Notice.Decode(SyncCrypto.Hex(idBytes), envelope.Item) is not { } opened)
            {
                return false;
            }

            notice = opened;
            recordId = idBytes;
            return true;
        }
        catch (Exception ex) when (ex is JsonException or InvalidOperationException or FormatException or CryptographicException or ArgumentException)
        {
            return false;
        }
    }
}

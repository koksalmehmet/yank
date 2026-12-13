// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Security;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.Data.Sqlite;
using Yank.Core;

namespace Yank.Windows;

internal enum SyncProvider
{
    Direct,
    Tailscale,
    NetBird,
    Cloudflare,
}

internal sealed class PrivateSyncTransport : IDisposable
{
    private const string LocalSessionHeader = "Yank-Local-Session";
    private const string LoopbackPrefix = "127.0.0.1:";
    private const string NotFoundMessage = "The server was not found on that network.";
    private const string ConnectionMessage = "Could not connect to the private network.";
    private const string SignInMessage = "Reconnect from Devices to sign in to your private network.";
    private const string CloudflareClientIdKey = "sync.cloudflare.clientId";
    private const string CloudflareClientIdEnvironment = "YANK_CLOUDFLARE_CLIENT_ID";
    private const int CloudflareClientIdLength = 32;
    private static readonly TimeSpan ConnectionTimeout = TimeSpan.FromMinutes(3);
    private static readonly Regex PeerName = new(@"\Ayank-sync-[0-9a-f]{32}\.", RegexOptions.CultureInvariant);
    private static readonly Regex WorkerName = new(@"\Ayank-sync\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.workers\.dev\z", RegexOptions.CultureInvariant);
    private static readonly JsonSerializerOptions EventJson = new(JsonSerializerDefaults.Web);

    private readonly YankDatabase _database;
    private readonly SemaphoreSlim _routeGate = new(1);
    private readonly CancellationTokenSource _stopping = new();
    private readonly Dictionary<string, Route> _routes = new(StringComparer.Ordinal);
    private readonly HashSet<Process> _children = [];

    public PrivateSyncTransport(YankDatabase database) => _database = database;

    public string? CloudflareClientId => _database.GetSetting(CloudflareClientIdKey);

    public void SaveCloudflareClientId(string text)
    {
        var trimmed = text.Trim();
        if (trimmed.Length != 0 && (trimmed.Length != CloudflareClientIdLength || !trimmed.All(char.IsAsciiHexDigit)))
        {
            throw new HttpRequestException("Enter a 32-character Cloudflare client ID using only 0–9 and A–F.");
        }

        var clientId = trimmed.Length == 0 ? null : trimmed.ToLowerInvariant();
        try
        {
            if (CloudflareClientId == clientId)
            {
                return;
            }

            if (clientId is null)
            {
                _database.DeleteSetting(CloudflareClientIdKey);
            }
            else
            {
                _database.SetSetting(CloudflareClientIdKey, clientId);
            }
        }
        catch (SqliteException ex)
        {
            Log.Write("Settings", ex);
            throw new HttpRequestException("Could not save the Cloudflare client ID. Try again.");
        }
    }

    public static bool IsAvailable(SyncProvider provider) =>
        provider == SyncProvider.Direct || File.Exists(HelperPath(provider));

    private static string HelperPath(SyncProvider provider) =>
        Path.Combine(AppContext.BaseDirectory, "yank-" + provider.ToString().ToLowerInvariant() + ".exe");

    private static bool IsHttpsOrigin(Uri origin) =>
        origin.Scheme == Uri.UriSchemeHttps && origin.Port == 443 && origin.HostNameType == UriHostNameType.Dns;

    private static SyncProvider? InferredProvider(Uri origin)
    {
        var host = origin.IdnHost;
        if (PeerName.IsMatch(host))
        {
            if (host.EndsWith(".ts.net", StringComparison.Ordinal)) return SyncProvider.Tailscale;
            if (host.EndsWith(".netbird.cloud", StringComparison.Ordinal)) return SyncProvider.NetBird;
        }

        return WorkerName.IsMatch(host) && IsAvailable(SyncProvider.Cloudflare) ? SyncProvider.Cloudflare : null;
    }

    public SyncProvider ResolveProvider(Uri origin, string? hint, SyncProvider? selected)
    {
        var advertised = hint switch
        {
            "tailscale" => SyncProvider.Tailscale,
            "netbird" => SyncProvider.NetBird,
            "cloudflare" => SyncProvider.Cloudflare,
            _ => (SyncProvider?)null,
        };
        var saved = SavedProvider(origin);
        var provider = selected ?? advertised ?? saved ?? InferredProvider(origin) ?? SyncProvider.Direct;
        if (advertised is { } network)
        {
            ValidateProvider(origin, network);
        }

        if (provider == SyncProvider.Direct)
        {
            if (PeerName.IsMatch(origin.IdnHost))
            {
                throw new HttpRequestException("Choose the private network for this server.");
            }
        }
        else
        {
            ValidateProvider(origin, provider);
        }

        return provider;
    }

    private static void ValidateProvider(Uri origin, SyncProvider provider)
    {
        var host = origin.IdnHost;
        if (!IsHttpsOrigin(origin)
            || PeerName.IsMatch(host) != (provider is SyncProvider.Tailscale or SyncProvider.NetBird)
            || (provider == SyncProvider.Tailscale && host.EndsWith(".netbird.cloud", StringComparison.Ordinal))
            || (provider == SyncProvider.NetBird && host.EndsWith(".ts.net", StringComparison.Ordinal)))
        {
            throw new HttpRequestException("The link is not for an HTTPS server on that network.");
        }
    }

    public async Task PrepareAsync(string server, SyncProvider provider, CancellationToken token)
    {
        var origin = new Uri(server);
        ResolveProvider(origin, null, provider);
        if (provider == SyncProvider.Direct)
        {
            if (SavedProvider(origin) == SyncProvider.Cloudflare)
            {
                _database.DeleteSetting(ProviderKey(origin));
            }

            return;
        }

        await GetRouteAsync(origin, provider, allowSignIn: true, token).ConfigureAwait(false);
        token.ThrowIfCancellationRequested();
        _database.SetSetting(ProviderKey(origin), provider.ToString());
    }

    public async Task<InviteLink> DiscoverCloudflareInviteAsync(CancellationToken token)
    {
        using var attempt = CancellationTokenSource.CreateLinkedTokenSource(token, _stopping.Token);
        attempt.CancelAfter(ConnectionTimeout);
        try
        {
            var clientId = CloudflareClientId;
            var ready = await StartAsync("", SyncProvider.Cloudflare, allowSignIn: true, clientId, attempt.Token).ConfigureAwait(false);
            var invite = ready.Invite ?? throw new HttpRequestException(ConnectionMessage);
            var origin = new Uri(invite.ServerAddress);

            // Discovery already authorized this Worker. Save its route so account setup can reuse it.
            await _routeGate.WaitAsync(attempt.Token).ConfigureAwait(false);
            try
            {
                lock (_children)
                {
                    attempt.Token.ThrowIfCancellationRequested();
                    if (_routes.Remove(origin.IdnHost, out var existing))
                    {
                        CloseRoute(existing);
                    }

                    _routes.Add(origin.IdnHost, new Route(SyncProvider.Cloudflare, new HttpMessageInvoker(CreateHandler()), CloudflareClientId: clientId));
                    _database.SetSetting(ProviderKey(origin), SyncProvider.Cloudflare.ToString());
                }
            }
            finally
            {
                _routeGate.Release();
            }

            return invite;
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested && !_stopping.IsCancellationRequested)
        {
            throw new HttpRequestException("Cloudflare took too long to connect.");
        }
    }

    public async Task ReconnectAsync(Uri origin, SyncProvider provider, CancellationToken token)
    {
        await GetRouteAsync(origin, provider, allowSignIn: true, token).ConfigureAwait(false);
    }

    public HttpMessageHandler? ForServer(string server)
    {
        var origin = new Uri(ServerAddress.Canonical(server));
        if (SavedProvider(origin) is { } provider)
        {
            return new Router(this, origin, provider);
        }

        return PeerName.IsMatch(origin.IdnHost) ? new Router(this, origin, SyncProvider.Direct) : null;
    }

    private static string ProviderKey(Uri origin) => "sync.provider." + origin.IdnHost;

    public SyncProvider? SavedProvider(Uri origin) =>
        origin.Scheme == Uri.UriSchemeHttps && origin.Port == 443
        && Enum.TryParse(_database.GetSetting(ProviderKey(origin)), out SyncProvider provider)
        && provider is SyncProvider.Tailscale or SyncProvider.NetBird or SyncProvider.Cloudflare ? provider : null;

    private async Task<Route> GetRouteAsync(Uri origin, SyncProvider provider, bool allowSignIn, CancellationToken token)
    {
        var host = origin.IdnHost;
        if (provider == SyncProvider.Direct)
        {
            throw new HttpRequestException("Choose Tailscale or NetBird for this private server.");
        }

        ValidateProvider(origin, provider);

        using var attempt = CancellationTokenSource.CreateLinkedTokenSource(token, _stopping.Token);
        attempt.CancelAfter(ConnectionTimeout);
        try
        {
            await _routeGate.WaitAsync(attempt.Token).ConfigureAwait(false);
            try
            {
                var clientId = provider == SyncProvider.Cloudflare ? CloudflareClientId : null;
                lock (_children)
                {
                    attempt.Token.ThrowIfCancellationRequested();
                    if (_routes.TryGetValue(host, out var route))
                    {
                        if (route.Provider == provider && route.CloudflareClientId == clientId && route.IsActive)
                        {
                            return route;
                        }

                        _routes.Remove(host);
                        CloseRoute(route);
                    }
                }

                var ready = await StartAsync(host, provider, allowSignIn, clientId, attempt.Token).ConfigureAwait(false);
                var connected = ready.Route ?? throw new HttpRequestException(ConnectionMessage);
                lock (_children)
                {
                    if (_stopping.IsCancellationRequested)
                    {
                        CloseRoute(connected);
                        _stopping.Token.ThrowIfCancellationRequested();
                    }

                    _routes.Add(host, connected);
                }

                return connected;
            }
            finally
            {
                _routeGate.Release();
            }
        }
        catch (OperationCanceledException) when (!token.IsCancellationRequested && !_stopping.IsCancellationRequested)
        {
            throw new HttpRequestException("The private network took too long to connect.");
        }
    }

    private async Task<(Route? Route, InviteLink? Invite)> StartAsync(
        string host, SyncProvider provider, bool allowSignIn, string? cloudflareClientId, CancellationToken token)
    {
        var name = provider.ToString().ToLowerInvariant();
        var executable = HelperPath(provider);
        if (!File.Exists(executable))
        {
            var label = provider == SyncProvider.NetBird ? "NetBird" : provider.ToString();
            throw new HttpRequestException(label + " is unavailable in this Yank installation.");
        }

        var hostKey = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(host)));
        var directory = Path.Combine(Paths.DataDirectory, "private-network", name, hostKey);
        var start = new ProcessStartInfo(executable)
        {
            WorkingDirectory = AppContext.BaseDirectory,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        foreach (var argument in new[] { "client", directory, host })
        {
            start.ArgumentList.Add(argument);
        }

        if (provider == SyncProvider.Cloudflare && cloudflareClientId is not null)
        {
            start.Environment[CloudflareClientIdEnvironment] = cloudflareClientId;
        }

        Process? child = null;
        try
        {
            Directory.CreateDirectory(directory);
            lock (_children)
            {
                token.ThrowIfCancellationRequested();
                child = Process.Start(start) ?? throw new HttpRequestException(ConnectionMessage);
                _children.Add(child);
            }

            // Provider diagnostics can include sign-in URLs. Drain them without recording them.
            child.BeginErrorReadLine();
            string? lastSignIn = null;
            while (await child.StandardOutput.ReadLineAsync(token).ConfigureAwait(false) is { } line)
            {
                var message = JsonSerializer.Deserialize<HelperEvent>(line, EventJson) ?? throw new HttpRequestException(ConnectionMessage);
                if (message.Error is { } error)
                {
                    throw new HttpRequestException(error switch
                    {
                        "notFound" => NotFoundMessage,
                        "noInvite" => "This Cloudflare server has no first-device invite. Use a pairing link from an existing device.",
                        "multiple" => "More than one Yank server was found. Paste the invite link for the one you want.",
                        _ => ConnectionMessage,
                    });
                }

                if (message.SignIn is { } signIn)
                {
                    if (!allowSignIn)
                    {
                        throw new HttpRequestException(SignInMessage);
                    }

                    if (signIn != lastSignIn)
                    {
                        OpenSignIn(signIn);
                        lastSignIn = signIn;
                    }

                    continue;
                }

                if (host.Length == 0)
                {
                    if (message is not { Host: { } worker, Invite: { } link, Local: null, Leaf: null, Session: null }
                        || !WorkerName.IsMatch(worker) || !link.StartsWith("https://", StringComparison.Ordinal)
                        || SyncLinks.Parse(link) is not InviteLink invite || invite.Network is not (null or "cloudflare")
                        || new Uri(invite.ServerAddress) is not { Scheme: "https", Port: 443 } address
                        || !string.Equals(address.IdnHost, worker, StringComparison.Ordinal))
                    {
                        throw new HttpRequestException("Cloudflare returned an invalid first-device invite.");
                    }

                    return (null, invite);
                }

                if (!string.Equals(message.Host, host, StringComparison.Ordinal))
                {
                    throw new HttpRequestException(ConnectionMessage);
                }

                if (provider == SyncProvider.Cloudflare && message is { Local: null, Leaf: null, Session: null })
                {
                    return (new Route(provider, new HttpMessageInvoker(CreateHandler()), CloudflareClientId: cloudflareClientId), null);
                }

                if (provider == SyncProvider.Cloudflare || !TryEndpoint(message.Local, out var endpoint)
                    || message.Leaf is not { Length: > 0 } leaf || message.Session is not { Length: > 0 } session
                    || !session.All(static c => c is >= '!' and <= '~'))
                {
                    throw new HttpRequestException(ConnectionMessage);
                }

                var pin = Convert.FromBase64String(leaf);
                var handler = CreateHandler();
                handler.SslOptions = new SslClientAuthenticationOptions
                {
                    RemoteCertificateValidationCallback = (_, certificate, _, _) => certificate is not null
                        && CryptographicOperations.FixedTimeEquals(certificate.GetRawCertData(), pin),
                };
                var route = new Route(provider, new HttpMessageInvoker(handler), endpoint, session, child);
                child = null;
                return (route, null);
            }

            throw new HttpRequestException(ConnectionMessage);
        }
        catch (Exception ex) when (ex is Win32Exception or IOException or UnauthorizedAccessException or JsonException or FormatException)
        {
            throw new HttpRequestException(ConnectionMessage);
        }
        finally
        {
            if (child is not null)
            {
                CloseChild(child);
            }
        }
    }

    private static bool TryEndpoint(string? local, out Uri? endpoint)
    {
        endpoint = null;
        return local is not null && local.StartsWith(LoopbackPrefix, StringComparison.Ordinal)
            && ushort.TryParse(local.AsSpan(LoopbackPrefix.Length), NumberStyles.None, CultureInfo.InvariantCulture, out var port)
            && port != 0 && Uri.TryCreate("https://" + LoopbackPrefix + port.ToString(CultureInfo.InvariantCulture), UriKind.Absolute, out endpoint);
    }

    private static void OpenSignIn(string address)
    {
        if (!Uri.TryCreate(address, UriKind.Absolute, out var uri) || uri.Scheme != Uri.UriSchemeHttps || uri.Port != 443
            || uri.HostNameType != UriHostNameType.Dns || uri.IsLoopback || uri.UserInfo.Length != 0)
        {
            throw new HttpRequestException(ConnectionMessage);
        }

        using var browser = Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });
    }

    private static SocketsHttpHandler CreateHandler() => new() { AllowAutoRedirect = false, UseProxy = false, UseCookies = false };

    private void CloseRoute(Route route)
    {
        route.Http.Dispose();
        if (route.Child is { } child)
        {
            CloseChild(child);
        }
    }

    private void CloseChild(Process child)
    {
        lock (_children)
        {
            _children.Remove(child);
            CloseInput(child);
            child.Dispose();
        }
    }

    private static void CloseInput(Process child)
    {
        try
        {
            child.StandardInput.Close();
        }
        catch (IOException)
        {
            // A closed or broken pipe has already signalled EOF to the helper.
        }
    }

    public void Dispose()
    {
        _stopping.Cancel();
        lock (_children)
        {
            foreach (var route in _routes.Values)
            {
                CloseRoute(route);
            }

            _routes.Clear();
            foreach (var child in _children)
            {
                CloseInput(child);
            }
        }
    }

    private sealed record HelperEvent(string? SignIn, string? Error, string? Host, string? Local, string? Leaf, string? Session, string? Invite);

    private sealed record Route(
        SyncProvider Provider, HttpMessageInvoker Http, Uri? Local = null, string? Session = null,
        Process? Child = null, string? CloudflareClientId = null)
    {
        public bool Failed { get; set; }
        public bool IsActive => !Failed && (Child is null || !Child.HasExited);
    }

    private sealed class Router(PrivateSyncTransport owner, Uri origin, SyncProvider provider) : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            if (request.RequestUri is not { IsAbsoluteUri: true } target || target.UserInfo.Length != 0
                || Uri.Compare(origin, target, UriComponents.SchemeAndServer, UriFormat.UriEscaped, StringComparison.OrdinalIgnoreCase) != 0
                || request.Headers.Contains(LocalSessionHeader))
            {
                throw new HttpRequestException(ConnectionMessage);
            }

            var route = await owner.GetRouteAsync(origin, provider, allowSignIn: false, cancellationToken).ConfigureAwait(false);
            if (route.Local is null)
            {
                return await route.Http.SendAsync(request, cancellationToken).ConfigureAwait(false);
            }

            request.RequestUri = new Uri(route.Local.GetLeftPart(UriPartial.Authority) + target.PathAndQuery);
            request.Headers.Add(LocalSessionHeader, route.Session);
            try
            {
                var response = await route.Http.SendAsync(request, cancellationToken).ConfigureAwait(false);
                if (response.StatusCode == HttpStatusCode.BadGateway)
                {
                    Invalidate(route);
                }

                return response;
            }
            catch (HttpRequestException)
            {
                Invalidate(route);
                throw;
            }
            finally
            {
                request.Headers.Remove(LocalSessionHeader);
                request.RequestUri = target;
            }
        }

        private void Invalidate(Route route)
        {
            // The next operation can reconnect. This request may already have reached the server.
            lock (owner._children)
            {
                route.Failed = true;
            }
        }
    }
}

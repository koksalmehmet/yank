// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Collections.Concurrent;
using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Yank.Core;

public class SyncException : Exception
{
    public const int QuotaExceededStatus = 413;
    public const string QuotaExceededCode = "quota-exceeded";
    public const int TooLargeStatus = 413;
    public const string TooLargeCode = "too-large";
    public const string QuotaExceededMessage = "Your server is out of space.";

    public SyncException(int status, string code, string message, StoredRecord? conflictRecord = null) : base(message)
    {
        Status = status;
        Code = code;
        ConflictRecord = conflictRecord;
    }

    public int Status { get; }
    public string Code { get; }
    public StoredRecord? ConflictRecord { get; }
}

public sealed class AccountUnknownException : SyncException
{
    public AccountUnknownException()
        : base(400, "account-unknown", "This server does not know that account. Pair this device again.")
    {
    }
}

public sealed class OidcRequiredException : SyncException
{
    public OidcRequiredException()
        : base(401, "oidc-required", "This server requires a sign-in through its identity provider.")
    {
    }
}

public sealed record ServerInfo(IReadOnlyList<int> Versions, long MaxRecordBytes, long MaxFileBytes, int MaxWaitSeconds, bool Push, IReadOnlyList<string> Features, bool ResumableUpload = false)
{
    private const string KeyRotationFeature = "key-rotation";
    private const string PairingTwoFeature = "pairing-2";
    private const string DevicesFeature = "devices";
    private const string NoticePushFeature = "notice-push";

    /// <summary>A server without this feature never rotates the account key, so devices cannot be removed one by one.</summary>
    public bool RotatesKeys => Features.Contains(KeyRotationFeature);

    /// <summary>A server without this feature only knows the older pairing with a typed confirmation.</summary>
    public bool PairsWithoutTyping => Features.Contains(PairingTwoFeature);

    public bool ListsDevices => Features.Contains(DevicesFeature);

    /// <summary>A server without this feature does not relay sealed alerts to phones.</summary>
    public bool PushesNotices => Features.Contains(NoticePushFeature);
}

/// <summary>A device signed in to the account on the server. The wrap key and its mac let a later key change reach the device.</summary>
public sealed record ServerDevice(
    string Id,
    string Name,
    string Kind,
    bool Current,
    string? RequestHash,
    string? Thumbprint,
    string? WrapKey,
    string? Mac,
    bool WrapPending,
    long LastSeenAt);

/// <summary>The public recovery data of an account (unpadded base64url), which a rotating device checks against its mac.</summary>
public sealed record ServerRecoveryData(string Handle, string Key, string SealKey, string Mac);

public sealed record ServerDeviceList(bool Gated, int Epoch, bool Recovery, ServerRecoveryData? RecoveryData, IReadOnlyList<ServerDevice> Devices, long RecoverySetAt);

public sealed record StoredRecord(string Collection, string Id, ulong Position, byte[] Salt, byte[] Ciphertext);

public sealed record RecordEntry(string Collection, string Id, ulong Position);

public sealed record RecordPage(IReadOnlyList<RecordEntry> Records, string Next, bool More);

public sealed record InboxItem(string Id, byte[] Encapsulated, byte[] Ciphertext, long ReceivedAt, string? Source, string? Kind);

public sealed record InboxPage(IReadOnlyList<InboxItem> Items, string Next, bool More);

public sealed record InboxAttachment(string Name, string Mime, byte[] Data);

public sealed record InboxPlain(int Version, string Text, string? Title, string? Sender, string Source, string Kind, long ReceivedAt, IReadOnlyList<InboxAttachment> Attachments, string? Save = null);

public sealed record ChangePage(IReadOnlyList<StoredRecord> Records, ulong Next, bool More, int Inbox);

public sealed partial class SyncClient : IDisposable
{
    public const string InboxSavePage = "page";
    public const string InboxSaveNote = "note";

    private const int InboxTextLimit = 1 << 20;
    private const int InboxTitleLimit = 1024;
    private const int InboxNameLimit = 64;
    private const int InboxSenderLimit = 256;
    private const int InboxAttachmentLimit = 32;

    private const int RefreshWindowSeconds = 30;
    private static readonly TimeSpan RevokeTimeout = TimeSpan.FromSeconds(5);
    private const int MaxNonceRetrySeconds = 60;
    private const int TokenLifetimeLimitSeconds = 86_400;
    private const string AuthorityGrantType = "urn:yank:params:oauth:grant-type:authority";
    private const string RefreshGrantType = "refresh_token";
    private const string AppKind = "app";
    private const string RecoveryFlag = "1";

    private static readonly JsonSerializerOptions JsonOptions = new() { PropertyNameCaseInsensitive = true };

    private readonly HttpClient _http;
    private readonly HttpClient _fileHttp;
    private readonly bool _ownsClient;
    private readonly string _origin;
    private readonly Func<string, IReadOnlyList<SyncRequestHeader>>? _requestHeaders;
    private readonly AccountKeys _keys;
    private readonly IDeviceKeyStore? _deviceKeys;
    private readonly IGrantStore? _grants;
    private readonly string _deviceName;
    private readonly object _keyGate = new();
    private IDeviceKey? _deviceKey;
    private bool _keyReplaced;
    private string? _nonce;

    private static readonly ConcurrentDictionary<string, AuthFlight> AuthInFlight = new(StringComparer.Ordinal);

    public SyncClient(string serverAddress, AccountKeys keys, HttpClient? http = null, IDeviceKeyStore? deviceKeys = null, IGrantStore? grants = null, string? deviceName = null,
        Func<string, IReadOnlyList<SyncRequestHeader>>? requestHeaders = null, HttpMessageHandler? transport = null)
    {
        _origin = ServerAddress.Canonical(serverAddress);
        if (!ServerAddress.AllowsPlainHttp(_origin))
        {
            throw new InvalidOperationException("Plain HTTP is only used for a server on this machine.");
        }

        if ((deviceKeys is null) != (grants is null))
        {
            throw new ArgumentException("Signing in needs both a device key store and a grant store.");
        }

        if (http is not null && (requestHeaders is not null || transport is not null))
        {
            throw new ArgumentException("Custom headers require a sync transport with redirects disabled.");
        }

        _keys = keys;
        _requestHeaders = requestHeaders;
        _deviceKeys = deviceKeys;
        _grants = grants;
        _deviceName = DeviceNames.Normalize(deviceName);
        if (http is null)
        {
            var handler = transport ?? new SocketsHttpHandler { AllowAutoRedirect = false };
            _http = new HttpClient(handler) { BaseAddress = new Uri(_origin), Timeout = TimeSpan.FromMinutes(2) };

            // A large file can take longer than any fixed time on a slow link, so its transfers have no overall limit.
            _fileHttp = new HttpClient(handler, disposeHandler: false) { BaseAddress = new Uri(_origin), Timeout = Timeout.InfiniteTimeSpan };
            _ownsClient = true;
        }
        else
        {
            _http = http;
            _fileHttp = http;
            _ownsClient = false;
        }
    }

    public string Origin => _origin;

    public AccountKeys Keys => _keys;

    public string DeviceName => _deviceName;

    public bool ServerAcceptedAccount { get; private set; }

    public Action<string>? AccountAccepted { get; set; }

    public async Task<ServerInfo> Info(CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Get, "/v1/info", null, false, cancellationToken).ConfigureAwait(false);
        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var info = JsonSerializer.Deserialize<InfoDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The server info was empty.");
        if (info.Versions is null || !info.Versions.Contains(1))
        {
            throw new SyncException((int)response.StatusCode, "bad-request", "This server does not speak the version Yank uses.");
        }

        return new ServerInfo(info.Versions, info.MaxRecordBytes, info.MaxFileBytes, info.MaxWaitSeconds, info.Push, info.Features ?? [], info.ResumableUpload);
    }

    public async Task<ServerDeviceList> ListDevices(CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Get, "/v1/devices", null, true, cancellationToken).ConfigureAwait(false);
        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var list = JsonSerializer.Deserialize<DeviceListDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The device list was empty.");
        var devices = new List<ServerDevice>();
        foreach (var device in list.Devices ?? [])
        {
            if (string.IsNullOrEmpty(device.Id))
            {
                throw new SyncException(200, "bad-request", "A device entry was missing its id.");
            }

            // lastSeenAt is the server's own sighting; lastUsedAt is the older field for a server that has none, and a
            // device never seen falls back to the day it was added.
            var seen = device.LastSeenAt > 0 ? device.LastSeenAt : device.LastUsedAt > 0 ? device.LastUsedAt : device.CreatedAt;
            devices.Add(new ServerDevice(device.Id, device.Name ?? "", device.Kind ?? "", device.Current, device.RequestHash, device.Thumbprint, device.WrapKey, device.Mac, device.WrapPending, seen));
        }

        var recovery = list.RecoveryData is { Handle: not null, Key: not null, SealKey: not null, Mac: not null } data
            ? new ServerRecoveryData(data.Handle, data.Key, data.SealKey, data.Mac)
            : null;
        return new ServerDeviceList(list.Gated, list.Epoch, list.Recovery, recovery, devices, list.RecoverySetAt);
    }

    public async Task CreateAccount(string enrolToken, CancellationToken cancellationToken)
    {
        RequireStores();
        if (enrolToken.Length == 0 || enrolToken.Any(static c => c is < (char)33 or > (char)126))
        {
            throw new InvalidOperationException("The enrolment token is not valid.");
        }

        await JoinOrRun("create", null, () => CreateAccountLocked(enrolToken, CancellationToken.None), cancellationToken).ConfigureAwait(false);
    }

    public async Task SignIn(CancellationToken cancellationToken)
    {
        RequireStores();
        await JoinOrRun("auth", null, () => SignInOrUnknownLocked(_deviceName, CancellationToken.None), cancellationToken).ConfigureAwait(false);
    }

    public async Task PutInboxKey(CancellationToken cancellationToken)
    {
        var json = "{\"record\":" + ProtocolJson.String(SyncCrypto.Base64Url(_keys.InboxRecord())) + "}";
        using var response = await Send(HttpMethod.Put, "/v1/inbox/key", Json(json), true, cancellationToken).ConfigureAwait(false);
        await Expect(response, HttpStatusCode.NoContent, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>Asks the relay, through the server, to show a sealed notice on the phone that owns the handle.</summary>
    public async Task PushNotice(byte[] handle, byte[] payload, CancellationToken cancellationToken)
    {
        var json = "{\"handle\":" + ProtocolJson.String(SyncCrypto.Base64Url(handle))
            + ",\"kind\":\"notice\",\"payload\":" + ProtocolJson.String(SyncCrypto.Base64Url(payload)) + "}";
        using var response = await Send(HttpMethod.Post, "/v1/push", Json(json), true, cancellationToken).ConfigureAwait(false);
        await Expect(response, HttpStatusCode.Accepted, cancellationToken).ConfigureAwait(false);
    }

    public async Task<InboxPage> ListInbox(string? after, CancellationToken cancellationToken)
    {
        var path = string.IsNullOrEmpty(after) ? "/v1/inbox" : "/v1/inbox?after=" + Uri.EscapeDataString(after);
        using var response = await Send(HttpMethod.Get, path, null, true, cancellationToken).ConfigureAwait(false);
        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var page = JsonSerializer.Deserialize<InboxPageDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The inbox list was empty.");
        var items = new List<InboxItem>();
        foreach (var item in page.Items ?? [])
        {
            if (item.Id is null || item.Enc is null || item.Ciphertext is null)
            {
                throw new SyncException(200, "bad-request", "An inbox item was missing a field.");
            }

            items.Add(new InboxItem(item.Id, SyncCrypto.FromBase64Url(item.Enc), SyncCrypto.FromBase64Url(item.Ciphertext), item.ReceivedAt, item.Source, item.Kind));
        }

        return new InboxPage(items, page.Next ?? "", page.More);
    }

    public InboxPlain ReadInbox(InboxItem item)
    {
        var json = Sealing.OpenInbox(_keys.InboxScalar, _keys.InboxPublic, _keys.XWingSeed, _keys.AccountId, SyncCrypto.FromHex(item.Id), item.Encapsulated, item.Ciphertext);
        var plain = JsonSerializer.Deserialize<InboxPlainDto>(json, JsonOptions) ?? throw new CryptographicException("The inbox item was empty.");
        string source;
        string kind;
        if (item.Source is not null && item.Kind is not null)
        {
            source = item.Source;
            kind = item.Kind;
        }
        else if (item.Source is null && item.Kind is null)
        {
            // When the listing omits both token fields, the sealed name and kind are the fallback.
            if (plain.Source is null || plain.Kind is null)
            {
                throw new FormatException("The inbox item is missing its token name and kind.");
            }

            source = plain.Source;
            kind = plain.Kind;
        }
        else
        {
            throw new FormatException("The server listed an inbox item with only one of its token name and kind.");
        }

        if (!IsValidInboxName(source) || kind is not ("webhook" or "agent" or "email"))
        {
            throw new FormatException("The inbox item has an invalid token name or kind.");
        }

        var isEmail = kind == "email";
        var text = plain.Text ?? "";
        if (plain.V != SyncCrypto.Version
            || Encoding.UTF8.GetByteCount(text) > InboxTextLimit
            || (plain.Title is not null && Encoding.UTF8.GetByteCount(plain.Title) > InboxTitleLimit)
            || (plain.Sender is not null && Encoding.UTF8.GetByteCount(plain.Sender) > InboxSenderLimit)
            || plain.ReceivedAt < 0
            || plain.ReceivedAt > long.MaxValue / 1000)
        {
            throw new FormatException("The inbox item has an invalid shape.");
        }

        // A marker this build does not know is no marker: the item is kept as an ordinary inbox item.
        var save = plain.Save is InboxSavePage or InboxSaveNote ? plain.Save : null;
        if (save is not null && kind != "webhook")
        {
            throw new FormatException("Only a webhook inbox item can ask to be saved.");
        }

        var attachments = new List<InboxAttachment>();
        if (plain.Attachments is not null)
        {
            if ((!isEmail && save != InboxSavePage) || plain.Attachments.Count > InboxAttachmentLimit)
            {
                throw new FormatException("The inbox item has invalid attachments.");
            }

            foreach (var entry in plain.Attachments)
            {
                if (string.IsNullOrEmpty(entry.Name) || string.IsNullOrEmpty(entry.Mime) || string.IsNullOrEmpty(entry.Data))
                {
                    throw new FormatException("An inbox attachment is missing a field.");
                }

                var data = SyncCrypto.FromBase64Url(entry.Data);
                if (data.Length == 0)
                {
                    throw new FormatException("An inbox attachment is empty.");
                }

                attachments.Add(new InboxAttachment(entry.Name, entry.Mime, data));
            }
        }

        if (!isEmail)
        {
            if (text.Length == 0)
            {
                throw new FormatException("The inbox item had no text.");
            }
        }
        else if (text.Length == 0 && string.IsNullOrEmpty(plain.Title) && attachments.Count == 0)
        {
            throw new FormatException("The email inbox item had no content.");
        }

        return new InboxPlain(plain.V, text, plain.Title, isEmail ? plain.Sender : null, source, kind, plain.ReceivedAt, attachments, save);
    }

    public async Task DeleteInbox(string id, CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Delete, "/v1/inbox/" + id, null, true, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode is HttpStatusCode.NoContent or HttpStatusCode.NotFound)
        {
            return;
        }

        await Throw(response, cancellationToken).ConfigureAwait(false);
    }

    public async Task<ulong> PutRecord(string collection, byte[] id, byte[] salt, byte[] ciphertext, ulong? basedOn, CancellationToken cancellationToken)
    {
        var path = "/v1/records/" + collection + "/" + SyncCrypto.Hex(id);
        var content = new ByteArrayContent(ciphertext);
        content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
        using var response = await Send(HttpMethod.Put, path, content, true, cancellationToken, request =>
        {
            request.Headers.TryAddWithoutValidation("Yank-Salt", SyncCrypto.Base64Url(salt));
            if (basedOn is null)
            {
                request.Headers.TryAddWithoutValidation("If-None-Match", "*");
            }
            else
            {
                request.Headers.TryAddWithoutValidation("If-Match", "\"" + basedOn.Value.ToString(CultureInfo.InvariantCulture) + "\"");
            }
        }).ConfigureAwait(false);
        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var position = JsonSerializer.Deserialize<PositionDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The record response had no position.");
        if (position.Position <= (basedOn ?? 0))
        {
            throw new SyncException(200, "bad-request", "The server returned a stale position.");
        }

        return position.Position;
    }

    /// <summary>
    /// Holds the request open for up to <paramref name="waitSeconds"/> until a record changes, and says whether one did.
    /// Used by a computer that wants to hear of a change at once.
    /// </summary>
    public async Task<bool> WaitForChange(ulong after, int waitSeconds, CancellationToken cancellationToken)
    {
        var page = await Changes(after, cancellationToken, waitSeconds, limit: 1).ConfigureAwait(false);
        return page.Records.Count > 0;
    }

    public async Task<ChangePage> Changes(ulong after, CancellationToken cancellationToken, int waitSeconds = 0, int? limit = null)
    {
        var path = "/v1/changes?after=" + after.ToString(CultureInfo.InvariantCulture)
            + (limit is { } count ? "&limit=" + count.ToString(CultureInfo.InvariantCulture) : "")
            + "&wait=" + waitSeconds.ToString(CultureInfo.InvariantCulture);
        using var response = await Send(HttpMethod.Get, path, null, true, cancellationToken).ConfigureAwait(false);
        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var page = JsonSerializer.Deserialize<ChangePageDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The changes response was empty.");
        var records = new List<StoredRecord>();
        foreach (var record in page.Records ?? [])
        {
            records.Add(ParseStoredRecord(record));
        }

        return new ChangePage(records, page.Next, page.More, page.Inbox);
    }

    public async Task<RecordPage> ListRecords(string? after, CancellationToken cancellationToken)
    {
        var path = string.IsNullOrEmpty(after) ? "/v1/records" : "/v1/records?after=" + Uri.EscapeDataString(after);
        using var response = await Send(HttpMethod.Get, path, null, true, cancellationToken).ConfigureAwait(false);
        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var page = JsonSerializer.Deserialize<RecordPageDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The record inventory response was empty.");
        var entries = new List<RecordEntry>();
        foreach (var entry in page.Records ?? [])
        {
            if (string.IsNullOrEmpty(entry.Collection) || string.IsNullOrEmpty(entry.Id) || entry.Position == 0)
            {
                throw new SyncException(200, "bad-request", "An inventory entry was missing a field.");
            }

            entries.Add(new RecordEntry(entry.Collection, entry.Id, entry.Position));
        }

        return new RecordPage(entries, page.Next ?? "", page.More);
    }

    public async Task<StoredRecord?> GetRecord(string collection, string id, CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Get, "/v1/records/" + collection + "/" + id, null, true, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotFound)
        {
            return null;
        }

        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var record = JsonSerializer.Deserialize<RecordDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The record was empty.");
        return ParseStoredRecord(record);
    }

    public async Task<string> CreateShare(byte[] id, byte[] ciphertext, long expiresAt, bool oneView, CancellationToken cancellationToken)
    {
        var json = "{\"id\":" + ProtocolJson.String(SyncCrypto.Hex(id))
            + ",\"ciphertext\":" + ProtocolJson.String(SyncCrypto.Base64Url(ciphertext))
            + ",\"expiresAt\":" + expiresAt.ToString(CultureInfo.InvariantCulture)
            + ",\"oneView\":" + (oneView ? "true" : "false") + "}";
        using var response = await Send(HttpMethod.Post, "/v1/shares", Json(json), true, cancellationToken).ConfigureAwait(false);
        var body = await Expect(response, HttpStatusCode.Created, cancellationToken).ConfigureAwait(false);
        var created = JsonSerializer.Deserialize<IdDto>(body, JsonOptions);
        return created?.Id ?? SyncCrypto.Hex(id);
    }

    public async Task DeleteShare(byte[] id, CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Delete, "/v1/shares/" + SyncCrypto.Hex(id), null, true, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotFound)
        {
            return;
        }

        await Expect(response, HttpStatusCode.NoContent, cancellationToken).ConfigureAwait(false);
    }

    public async Task PostPairing(string kind, string pairingIdHex, byte[] message, CancellationToken cancellationToken)
    {
        var json = "{\"id\":" + ProtocolJson.String(pairingIdHex) + ",\"message\":" + ProtocolJson.String(SyncCrypto.Base64Url(message)) + "}";
        using var response = await Send(HttpMethod.Post, "/v1/pairing/" + kind, Json(json), false, cancellationToken).ConfigureAwait(false);
        await Expect(response, HttpStatusCode.NoContent, cancellationToken).ConfigureAwait(false);
    }

    public async Task<IReadOnlyList<byte[]>> FetchPairing(string pairingIdHex, string kind, CancellationToken cancellationToken)
    {
        var json = "{\"id\":" + ProtocolJson.String(pairingIdHex) + ",\"kind\":" + ProtocolJson.String(kind) + "}";
        using var response = await Send(HttpMethod.Post, "/v1/pairing/fetch", Json(json), false, cancellationToken).ConfigureAwait(false);
        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var page = JsonSerializer.Deserialize<PairingPageDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The pairing response was empty.");
        var messages = new List<byte[]>();
        foreach (var message in page.Messages ?? [])
        {
            messages.Add(SyncCrypto.FromBase64Url(message));
        }

        return messages;
    }

    /// <summary>Uploads a sealed file from a stream, in one request. A failed upload starts again.</summary>
    public async Task PutFileStream(string idHex, Func<Stream> openSealed, long sealedLength, CancellationToken cancellationToken)
    {
        using var response = await SendStreamed(HttpMethod.Put, "/v1/files/" + idHex, openSealed, sealedLength, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode is HttpStatusCode.Created or HttpStatusCode.OK)
        {
            return;
        }

        await Throw(response, cancellationToken).ConfigureAwait(false);
    }

    public Task UploadFile(string idHex, byte[] sealedFile, bool resumable, CancellationToken cancellationToken) =>
        UploadFile(idHex, offset => new MemoryStream(sealedFile, writable: false) { Position = offset }, sealedFile.Length, resumable, cancellationToken);

    public async Task UploadFile(string idHex, Func<long, Stream> openSealedFrom, long sealedLength, bool resumable, CancellationToken cancellationToken)
    {
        if (!resumable)
        {
            await PutFileStream(idHex, () => openSealedFrom(0), sealedLength, cancellationToken).ConfigureAwait(false);
            return;
        }

        var progress = await StartUpload(idHex, sealedLength, cancellationToken).ConfigureAwait(false);
        var failures = 0;
        while (!progress.Done)
        {
            var before = progress.Offset;
            try
            {
                progress = await SendPieces(idHex, before, openSealedFrom, sealedLength, cancellationToken).ConfigureAwait(false);
            }
            catch (Exception ex) when (IsInterrupted(ex, cancellationToken) && failures + 1 < MaxUploadFailures)
            {
                failures++;
                await Task.Delay(UploadRetryDelay * failures, cancellationToken).ConfigureAwait(false);
                progress = await StartUpload(idHex, sealedLength, cancellationToken).ConfigureAwait(false);
                continue;
            }

            if (progress.Offset > before)
            {
                failures = 0;
            }
            else if (++failures >= MaxUploadFailures)
            {
                throw new SyncException((int)HttpStatusCode.Conflict, "conflict", "Your server would not take the next part of the file.");
            }
        }
    }

    private const string UploadOffsetHeader = "Yank-Upload-Offset";
    private const int MaxPieceChunks = 3;
    private const int MaxUploadFailures = 5;
    private static readonly TimeSpan UploadRetryDelay = TimeSpan.FromSeconds(2);

    private readonly record struct UploadProgress(long Offset, bool Done);

    private static string UploadPath(string idHex) => "/v1/files/" + idHex + "/upload";

    private static bool IsInterrupted(Exception exception, CancellationToken cancellationToken) =>
        exception is HttpRequestException
        || (exception is TaskCanceledException && !cancellationToken.IsCancellationRequested)
        || exception is SyncException { Status: >= 500 or (int)HttpStatusCode.NotFound };

    private async Task<UploadProgress> StartUpload(string idHex, long sealedLength, CancellationToken cancellationToken)
    {
        var json = "{\"length\":" + sealedLength.ToString(CultureInfo.InvariantCulture) + "}";
        using var response = await Send(HttpMethod.Post, UploadPath(idHex), Json(json), true, cancellationToken).ConfigureAwait(false);
        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var progress = JsonSerializer.Deserialize<UploadDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The upload answer was empty.");
        return CheckedProgress(progress, sealedLength);
    }

    /// <summary>Drops a pending upload so its declared length stops counting toward the account's quota.</summary>
    public async Task CancelUpload(string idHex, CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Delete, UploadPath(idHex), null, true, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode is HttpStatusCode.NoContent or HttpStatusCode.NotFound)
        {
            return;
        }

        await Throw(response, cancellationToken).ConfigureAwait(false);
    }

    private async Task<UploadProgress> SendPieces(string idHex, long offset, Func<long, Stream> openSealedFrom, long sealedLength, CancellationToken cancellationToken)
    {
        if (offset != 0 && (offset <= 1 || (offset - 1) % SyncCrypto.SealedChunkSize != 0))
        {
            throw new SyncException((int)HttpStatusCode.Conflict, "conflict", "Your server is part-way through the file at a place that cannot be continued.");
        }

        await using var body = openSealedFrom(offset);
        var progress = new UploadProgress(offset, false);
        while (!progress.Done)
        {
            var piece = new byte[PieceLength(progress.Offset, sealedLength)];
            await body.ReadExactlyAsync(piece, cancellationToken).ConfigureAwait(false);
            var next = await PatchUpload(idHex, progress.Offset, piece, sealedLength, cancellationToken).ConfigureAwait(false);
            var expected = progress.Offset + piece.Length;
            progress = next;
            if (!next.Done && next.Offset != expected)
            {
                return next;
            }
        }

        return progress;
    }

    private static int PieceLength(long offset, long sealedLength)
    {
        var whole = (offset == 0 ? 1L : 0L) + (long)MaxPieceChunks * SyncCrypto.SealedChunkSize;
        return (int)Math.Min(whole, sealedLength - offset);
    }

    private async Task<UploadProgress> PatchUpload(string idHex, long offset, byte[] piece, long sealedLength, CancellationToken cancellationToken)
    {
        var content = new ByteArrayContent(piece);
        content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
        using var response = await Send(
            HttpMethod.Patch,
            UploadPath(idHex),
            content,
            true,
            cancellationToken,
            request => request.Headers.TryAddWithoutValidation(UploadOffsetHeader, offset.ToString(CultureInfo.InvariantCulture)),
            files: true).ConfigureAwait(false);
        var status = response.StatusCode == HttpStatusCode.Created ? HttpStatusCode.Created : response.StatusCode == HttpStatusCode.Conflict ? HttpStatusCode.Conflict : HttpStatusCode.OK;
        var body = await Expect(response, status, cancellationToken).ConfigureAwait(false);
        var progress = JsonSerializer.Deserialize<UploadDto>(body, JsonOptions) ?? throw new SyncException((int)status, "bad-request", "The upload answer was empty.");
        return CheckedProgress(progress, sealedLength);
    }

    private static UploadProgress CheckedProgress(UploadDto progress, long sealedLength)
    {
        if (progress.Offset < 0 || progress.Offset > sealedLength)
        {
            throw new SyncException(200, "bad-request", "The server named a place outside the file.");
        }

        return new UploadProgress(progress.Offset, progress.Done || progress.Offset == sealedLength);
    }

    /// <summary>
    /// Downloads a sealed file into a part file, continuing from what is already there with a Range request. Returns false when
    /// the server has no such file. The part file never grows past <paramref name="sealedLength"/>, the size the file's record names:
    /// a server that sends more is refused and the part file is removed.
    /// </summary>
    public async Task<bool> DownloadFile(string idHex, string partPath, long sealedLength, CancellationToken cancellationToken)
    {
        var have = File.Exists(partPath) ? new FileInfo(partPath).Length : 0;
        if (have > sealedLength)
        {
            File.Delete(partPath);
            have = 0;
        }

        for (var attempt = 0; attempt < 2; attempt++)
        {
            using var response = await Send(HttpMethod.Get, "/v1/files/" + idHex, null, true, cancellationToken, request =>
            {
                if (have > 0)
                {
                    request.Headers.Range = new RangeHeaderValue(have, null);
                }
            }, files: true).ConfigureAwait(false);
            if (response.StatusCode == HttpStatusCode.NotFound)
            {
                return false;
            }

            if (response.StatusCode == HttpStatusCode.RequestedRangeNotSatisfiable && have > 0)
            {
                File.Delete(partPath);
                have = 0;
                continue;
            }

            if (response.StatusCode is not (HttpStatusCode.OK or HttpStatusCode.PartialContent))
            {
                await Throw(response, cancellationToken).ConfigureAwait(false);
            }

            var resumed = response.StatusCode == HttpStatusCode.PartialContent;
            var allowed = sealedLength - (resumed ? have : 0);
            bool withinSize;
            await using var body = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
            await using (var destination = new FileStream(partPath, resumed ? FileMode.Append : FileMode.Create, FileAccess.Write, FileShare.None))
            {
                withinSize = await CopyBoundedAsync(body, destination, allowed, cancellationToken).ConfigureAwait(false);
            }

            if (!withinSize)
            {
                File.Delete(partPath);
                throw new InvalidOperationException("The server sent more than the size this file is recorded with.");
            }

            return true;
        }

        throw new SyncException(416, "bad-request", "The server could not continue the download.");
    }

    private const int DownloadBufferBytes = 81920;

    /// <summary>Copies at most <paramref name="limit"/> bytes. False when the source held more than that.</summary>
    private static async Task<bool> CopyBoundedAsync(Stream source, Stream destination, long limit, CancellationToken cancellationToken)
    {
        var buffer = new byte[DownloadBufferBytes];
        var remaining = limit;
        while (true)
        {
            var read = await source.ReadAsync(buffer.AsMemory(0, (int)Math.Min(buffer.Length, remaining + 1)), cancellationToken).ConfigureAwait(false);
            if (read == 0)
            {
                return true;
            }

            if (read > remaining)
            {
                return false;
            }

            await destination.WriteAsync(buffer.AsMemory(0, read), cancellationToken).ConfigureAwait(false);
            remaining -= read;
        }
    }

    public async Task<byte[]?> GetFile(string idHex, CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Get, "/v1/files/" + idHex, null, true, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotFound)
        {
            return null;
        }

        if (response.StatusCode != HttpStatusCode.OK)
        {
            await Throw(response, cancellationToken).ConfigureAwait(false);
        }

        return await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
    }

    public async Task DeleteFile(string idHex, CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Delete, "/v1/files/" + idHex, null, true, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode is HttpStatusCode.NoContent or HttpStatusCode.NotFound)
        {
            return;
        }

        await Throw(response, cancellationToken).ConfigureAwait(false);
    }

    public async Task RevokeOwnGrant(CancellationToken cancellationToken)
    {
        if (_deviceKeys is null || _grants is null)
        {
            return;
        }

        using var limit = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        limit.CancelAfter(RevokeTimeout);
        try
        {
            await RevokeOwnGrantLimited(limit.Token).ConfigureAwait(false);
        }
        catch (Exception)
        {
        }
    }

    public void Dispose()
    {
        if (_ownsClient)
        {
            _fileHttp.Dispose();
            _http.Dispose();
        }
    }

    private async Task<HttpResponseMessage> Send(HttpMethod method, string path, HttpContent? content, bool authorize, CancellationToken cancellationToken, Action<HttpRequestMessage>? prepare = null, bool files = false)
    {
        if (!authorize)
        {
            using var request = new HttpRequestMessage(method, path) { Content = content };
            prepare?.Invoke(request);
            return await SendRequest(request, cancellationToken).ConfigureAwait(false);
        }

        RequireStores();
        var payload = await Buffer(content, cancellationToken).ConfigureAwait(false);
        var token = await AccessToken(null, cancellationToken).ConfigureAwait(false);
        var response = await SendProof(method, path, payload, token, false, prepare, cancellationToken, files).ConfigureAwait(false);
        if (response.StatusCode != HttpStatusCode.Unauthorized)
        {
            return response;
        }

        var code = await ErrorCode(response, cancellationToken).ConfigureAwait(false);
        if (code == "oidc-required")
        {
            response.Dispose();
            throw new OidcRequiredException();
        }

        if (code == "invalid_dpop_proof")
        {
            return response;
        }

        response.Dispose();
        var refreshed = await AccessToken(token, cancellationToken).ConfigureAwait(false);
        return await SendProof(method, path, payload, refreshed, false, prepare, cancellationToken, files).ConfigureAwait(false);
    }

    private async Task<HttpResponseMessage> SendRequest(HttpRequestMessage request, CancellationToken cancellationToken, bool nonceRoute = false, bool files = false)
    {
        if (_requestHeaders is not null)
        {
            var origin = new Uri(_origin);
            if (request.RequestUri is not Uri uri
                || !Uri.TryCreate(origin, uri, out var target)
                || Uri.Compare(origin, target, UriComponents.SchemeAndServer, UriFormat.UriEscaped, StringComparison.OrdinalIgnoreCase) != 0)
            {
                throw Unreachable();
            }

            request.RequestUri = target;
            foreach (var header in _requestHeaders(_origin))
            {
                if (!request.Headers.TryAddWithoutValidation(header.Name, header.Value))
                {
                    throw Unreachable();
                }
            }
        }

        var response = files
            ? await _fileHttp.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken).ConfigureAwait(false)
            : await _http.SendAsync(request, cancellationToken).ConfigureAwait(false);
        try
        {
            var mediaType = response.Content.Headers.ContentType?.MediaType;
            var authorized = request.Headers.Contains("Authorization");
            if ((int)response.StatusCode is >= 300 and < 400
                || string.Equals(mediaType, "text/html", StringComparison.OrdinalIgnoreCase)
                || string.Equals(mediaType, "application/xhtml+xml", StringComparison.OrdinalIgnoreCase)
                || !await HasYankAuthResponse(response, mediaType, nonceRoute, authorized, cancellationToken).ConfigureAwait(false))
            {
                throw Unreachable(response.StatusCode);
            }

            return response;
        }
        catch
        {
            response.Dispose();
            throw;
        }
    }

    private static async Task<bool> HasYankAuthResponse(HttpResponseMessage response, string? mediaType, bool nonceRoute, bool authorized, CancellationToken cancellationToken)
    {
        if (response.StatusCode is not (HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden))
        {
            return true;
        }

        if ((!nonceRoute && !authorized)
            || !string.Equals(mediaType, "application/json", StringComparison.OrdinalIgnoreCase)
            || (nonceRoute && !response.Headers.Contains("DPoP-Nonce")))
        {
            return false;
        }

        var code = await ErrorCode(response, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.Forbidden)
        {
            return code is "forbidden" or "device-not-approved";
        }

        return code == "oidc-required"
            || (code is "unauthorized" or "invalid_dpop_proof"
                && (nonceRoute || response.Headers.WwwAuthenticate.Any(static challenge =>
                    string.Equals(challenge.Scheme, "DPoP", StringComparison.OrdinalIgnoreCase))));
    }

    private static HttpRequestException Unreachable(HttpStatusCode? status = null) =>
        new("Could not reach the server.", null, status);

    private static ByteArrayContent Json(string json)
    {
        var content = new ByteArrayContent(Encoding.UTF8.GetBytes(json));
        content.Headers.ContentType = new MediaTypeHeaderValue("application/json") { CharSet = "utf-8" };
        return content;
    }

    private static async Task<byte[]> Expect(HttpResponseMessage response, HttpStatusCode status, CancellationToken cancellationToken)
    {
        if (response.StatusCode != status)
        {
            await Throw(response, cancellationToken).ConfigureAwait(false);
        }

        return await Read(response, cancellationToken).ConfigureAwait(false);
    }

    private static async Task Throw(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        var body = await Read(response, cancellationToken).ConfigureAwait(false);
        var code = "bad-request";
        StoredRecord? conflictRecord = null;
        if (body.Length > 0)
        {
            try
            {
                var error = JsonSerializer.Deserialize<ErrorDto>(body, JsonOptions);
                if (!string.IsNullOrEmpty(error?.Error))
                {
                    code = error.Error;
                }

                if (response.StatusCode == HttpStatusCode.PreconditionFailed && error?.Record is not null)
                {
                    conflictRecord = ParseStoredRecord(error.Record);
                }
            }
            catch (JsonException)
            {
                code = "bad-request";
            }
            catch (FormatException)
            {
                code = "bad-request";
            }
        }

        if ((int)response.StatusCode == 401 && code == "oidc-required")
        {
            throw new OidcRequiredException();
        }

        if ((int)response.StatusCode == SyncException.QuotaExceededStatus && code == SyncException.QuotaExceededCode)
        {
            throw new SyncException(SyncException.QuotaExceededStatus, code, SyncException.QuotaExceededMessage);
        }

        throw new SyncException((int)response.StatusCode, code, "The server answered " + (int)response.StatusCode + " " + code + ".", conflictRecord);
    }

    private async Task<SyncGrant> CreateAccountLocked(string enrolToken, CancellationToken cancellationToken)
    {
        var generation = GrantGeneration();
        var body = SyncForm.Body(
            ("account", SyncCrypto.Hex(_keys.AccountId)),
            ("authority_key", SyncCrypto.Base64Url(_keys.AuthorityPublic)),
            ("name", _deviceName));
        using var response = await ExchangeNonce("/v1/accounts", body, request =>
        {
            request.Headers.TryAddWithoutValidation("Yank-Enrol", enrolToken);
        }, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode is not (HttpStatusCode.Created or HttpStatusCode.OK))
        {
            await Throw(response, cancellationToken).ConfigureAwait(false);
        }

        var issued = await Read(response, cancellationToken).ConfigureAwait(false);
        ServerAcceptedAccount = true;
        AccountAccepted?.Invoke(_origin);
        if (response.StatusCode == HttpStatusCode.Created)
        {
            var grant = ReadGrant(issued, _deviceName, null);
            DropReplacedGrants();
            SaveGrant(grant, generation);
            return grant;
        }

        return await SignInOrUnknownLocked(_deviceName, cancellationToken, generation).ConfigureAwait(false);
    }

    private async Task<string> AccessToken(string? replacing, CancellationToken cancellationToken)
    {
        var grant = await JoinOrRun("auth", replacing, () => RenewLocked(replacing, CancellationToken.None), cancellationToken).ConfigureAwait(false);
        return grant.AccessToken;
    }

    private async Task<SyncGrant> RenewLocked(string? replacing, CancellationToken cancellationToken)
    {
        var generation = GrantGeneration();
        DropReplacedGrants();
        var grant = CurrentGrant();
        if (grant is not null && grant.AccessToken != replacing && !Due(grant))
        {
            return grant;
        }

        if (grant is not null)
        {
            try
            {
                return await RefreshLocked(grant, cancellationToken, generation).ConfigureAwait(false);
            }
            catch (SyncException ex) when (ex is not AccountUnknownException && ex.Status == 400 && ex.Code == "invalid_grant")
            {
                _grants!.Delete(_origin, _keys.AccountId);
                return await SignInOrUnknownLocked(grant.DeviceName, cancellationToken, generation).ConfigureAwait(false);
            }
        }

        return await SignInOrUnknownLocked(_deviceName, cancellationToken, generation).ConfigureAwait(false);
    }

    private async Task<SyncGrant> SignInOrUnknownLocked(string name, CancellationToken cancellationToken, long? generation = null, byte[]? recoveryAuthority = null)
    {
        var captured = generation ?? GrantGeneration();
        try
        {
            return await PerformSignInLocked(name, cancellationToken, captured, recoveryAuthority).ConfigureAwait(false);
        }
        catch (SyncException ex) when (ex is not AccountUnknownException && ex.Status == 400 && ex.Code == "invalid_grant")
        {
            try
            {
                return await PerformSignInLocked(name, cancellationToken, captured, recoveryAuthority).ConfigureAwait(false);
            }
            catch (SyncException again) when (again is not AccountUnknownException && again.Status == 400 && again.Code == "invalid_grant")
            {
                throw new AccountUnknownException();
            }
        }
    }

    private async Task<SyncGrant> PerformSignInLocked(string name, CancellationToken cancellationToken, long generation, byte[]? recoveryAuthority)
    {
        if (!DeviceNames.IsValid(name))
        {
            throw new InvalidOperationException("The device name is not valid.");
        }

        DropReplacedGrants();
        var restartedChallenge = false;
        int? tokenSlotWait = null;
        for (;;)
        {
            var challengeBody = SyncForm.Body(("account", SyncCrypto.Hex(_keys.AccountId)));
            using var challenge = await ExchangeNonce("/v1/oauth/challenge", challengeBody, null, cancellationToken).ConfigureAwait(false);
            var challengeBytes = await Expect(challenge, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
            var parsed = JsonSerializer.Deserialize<ChallengeDto>(challengeBytes, JsonOptions) ?? throw new SyncException(200, "bad-request", "The sign-in challenge was empty.");
            if (parsed.ChallengeId is null || parsed.ServerKey is null || parsed.ExpiresAt <= 0)
            {
                throw new SyncException(200, "bad-request", "The sign-in challenge was missing a field.");
            }

            var challengeId = DecodeFixed(parsed.ChallengeId, SyncCrypto.IdSize);
            var serverKey = DecodeFixed(parsed.ServerKey, SyncCrypto.KeySize);
            var signingKey = DeviceKey();
            var proof = AccountKeys.AuthorityProofFor(recoveryAuthority ?? _keys.AuthorityKey, _keys.AccountId, serverKey, challengeId, SyncDPoP.Thumbprint(signingKey.X, signingKey.Y), _origin);
            var fields = new List<(string Name, string Value)>
            {
                ("grant_type", AuthorityGrantType),
                ("challenge_id", SyncCrypto.Base64Url(challengeId)),
                ("proof", SyncCrypto.Base64Url(proof)),
                ("name", name),
                ("kind", AppKind),
            };
            if (recoveryAuthority is not null)
            {
                fields.Add(("recovery", RecoveryFlag));
            }

            var tokenBody = SyncForm.Body([.. fields]);
            HttpResponseMessage? token = null;
            var startNewChallenge = false;
            try
            {
                while (true)
                {
                    if (tokenSlotWait is int extra)
                    {
                        tokenSlotWait = null;
                        await Task.Delay(TimeSpan.FromSeconds(extra), cancellationToken).ConfigureAwait(false);
                    }

                    token?.Dispose();
                    token = await ExchangeNonce("/v1/oauth/token", tokenBody, null, cancellationToken, retryOnRateLimit: false).ConfigureAwait(false);
                    if (token.StatusCode == HttpStatusCode.TooManyRequests && RetryAfterSeconds(token) is int delay && delay > 0)
                    {
                        await Task.Delay(TimeSpan.FromSeconds(delay), cancellationToken).ConfigureAwait(false);
                        if (Now() < parsed.ExpiresAt)
                        {
                            continue;
                        }

                        if (!restartedChallenge)
                        {
                            restartedChallenge = true;
                            tokenSlotWait = delay;
                            startNewChallenge = true;
                        }

                        break;
                    }

                    break;
                }

                if (startNewChallenge)
                {
                    continue;
                }

                var tokenBytes = await Expect(token!, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
                var grant = ReadGrant(tokenBytes, name, null);
                SaveGrant(grant, generation);
                return grant;
            }
            finally
            {
                token?.Dispose();
            }
        }
    }

    private async Task RevokeOwnGrantLimited(CancellationToken cancellationToken)
    {
        var grant = CurrentGrant();
        if (grant is null || !IsGrantId(grant.GrantId))
        {
            return;
        }

        if (Due(grant))
        {
            try
            {
                grant = await RefreshLocked(grant, cancellationToken, GrantGeneration()).ConfigureAwait(false);
            }
            catch (SyncException)
            {
                return;
            }
        }

        using var response = await SendProof(
            HttpMethod.Delete,
            "/v1/grants/" + grant.GrantId,
            null,
            grant.AccessToken,
            false,
            null,
            cancellationToken).ConfigureAwait(false);
        if (response.StatusCode is HttpStatusCode.NoContent or HttpStatusCode.NotFound)
        {
            return;
        }
    }

    private async Task<SyncGrant> RefreshLocked(SyncGrant grant, CancellationToken cancellationToken, long generation)
    {
        var body = SyncForm.Body(
            ("grant_type", RefreshGrantType),
            ("refresh_token", grant.RefreshToken));
        using var response = await ExchangeNonce("/v1/oauth/token", body, null, cancellationToken).ConfigureAwait(false);
        var tokenBytes = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var issued = ReadGrant(tokenBytes, grant.DeviceName, grant.RefreshToken);
        SaveGrant(issued, generation);
        return issued;
    }

    private long GrantGeneration() => _grants?.Generation ?? 0;

    private void SaveGrant(SyncGrant grant, long generation)
    {
        _grants?.Save(grant, generation);
    }

    private async Task<HttpResponseMessage> ExchangeNonce(string path, byte[] body, Action<HttpRequestMessage>? prepare, CancellationToken cancellationToken, bool retryOnRateLimit = true)
    {
        var response = await NonceAttempt(path, body, prepare, cancellationToken).ConfigureAwait(false);
        var delay = RetryAfterSeconds(response);
        if (!retryOnRateLimit || response.StatusCode != HttpStatusCode.TooManyRequests || delay is null)
        {
            return response;
        }

        response.Dispose();
        await Task.Delay(TimeSpan.FromSeconds(delay.Value), cancellationToken).ConfigureAwait(false);
        return await NonceAttempt(path, body, prepare, cancellationToken).ConfigureAwait(false);
    }

    private async Task<HttpResponseMessage> NonceAttempt(string path, byte[] body, Action<HttpRequestMessage>? prepare, CancellationToken cancellationToken)
    {
        var response = await PostNonceOnce(path, body, prepare, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode != HttpStatusCode.BadRequest)
        {
            return response;
        }

        var code = await ErrorCode(response, cancellationToken).ConfigureAwait(false);
        if (code != "use_dpop_nonce")
        {
            return response;
        }

        response.Dispose();
        return await PostNonceOnce(path, body, prepare, cancellationToken).ConfigureAwait(false);
    }

    private async Task<HttpResponseMessage> PostNonceOnce(string path, byte[] body, Action<HttpRequestMessage>? prepare, CancellationToken cancellationToken)
    {
        using var request = new HttpRequestMessage(HttpMethod.Post, path);
        prepare?.Invoke(request);
        AddProof(request, path, null, true);
        var content = new ByteArrayContent(body);
        content.Headers.ContentType = new MediaTypeHeaderValue(SyncForm.ContentType);
        request.Content = content;
        var response = await SendRequest(request, cancellationToken, nonceRoute: true).ConfigureAwait(false);
        ObserveNonce(response);
        return response;
    }

    private async Task<HttpResponseMessage> SendProof(HttpMethod method, string path, BufferedBody? body, string? token, bool nonceRoute, Action<HttpRequestMessage>? prepare, CancellationToken cancellationToken, bool files = false)
    {
        using var request = new HttpRequestMessage(method, path);
        prepare?.Invoke(request);
        AddProof(request, path, token, nonceRoute);
        if (body is not null)
        {
            var content = new ByteArrayContent(body.Value.Bytes);
            if (body.Value.MediaType is not null)
            {
                content.Headers.ContentType = new MediaTypeHeaderValue(body.Value.MediaType) { CharSet = body.Value.Charset };
            }

            request.Content = content;
        }

        return await SendRequest(request, cancellationToken, files: files).ConfigureAwait(false);
    }

    /// <summary>Sends a body that is too large to hold in memory. The body is opened again for each attempt.</summary>
    private async Task<HttpResponseMessage> SendStreamed(HttpMethod method, string path, Func<Stream> openBody, long length, CancellationToken cancellationToken)
    {
        RequireStores();
        var token = await AccessToken(null, cancellationToken).ConfigureAwait(false);
        var response = await SendStreamProof(method, path, openBody, length, token, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode != HttpStatusCode.Unauthorized)
        {
            return response;
        }

        var code = await ErrorCode(response, cancellationToken).ConfigureAwait(false);
        if (code == "oidc-required")
        {
            response.Dispose();
            throw new OidcRequiredException();
        }

        if (code == "invalid_dpop_proof")
        {
            return response;
        }

        response.Dispose();
        var refreshed = await AccessToken(token, cancellationToken).ConfigureAwait(false);
        return await SendStreamProof(method, path, openBody, length, refreshed, cancellationToken).ConfigureAwait(false);
    }

    private async Task<HttpResponseMessage> SendStreamProof(HttpMethod method, string path, Func<Stream> openBody, long length, string? token, CancellationToken cancellationToken)
    {
        using var request = new HttpRequestMessage(method, path);
        AddProof(request, path, token, false);
        var content = new StreamContent(openBody());
        content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
        content.Headers.ContentLength = length;
        request.Content = content;
        return await SendRequest(request, cancellationToken, files: true).ConfigureAwait(false);
    }

    private void AddProof(HttpRequestMessage request, string path, string? token, bool nonceRoute)
    {
        var proof = SyncDPoP.Proof(DeviceKey(), request.Method.Method.ToUpperInvariant(), ProofHtu(path), Now(), SyncCrypto.Random(SyncDPoP.MinJtiBytes), token, nonceRoute ? _nonce : null);
        request.Headers.TryAddWithoutValidation("DPoP", proof);
        if (token is not null)
        {
            request.Headers.TryAddWithoutValidation("Authorization", "DPoP " + token);
        }
    }

    private string ProofHtu(string path)
    {
        var end = path.IndexOfAny(['?', '#']);
        var raw = end >= 0 ? path[..end] : path;
        if (raw.Length == 0 || raw[0] != '/')
        {
            throw new InvalidOperationException("The request path is missing.");
        }

        return _origin + raw;
    }

    private void ObserveNonce(HttpResponseMessage response)
    {
        if (!response.Headers.TryGetValues("DPoP-Nonce", out var values))
        {
            return;
        }

        foreach (var value in values)
        {
            if (TryNonce(value, out var canonical))
            {
                _nonce = canonical;
            }
        }
    }

    private static bool TryNonce(string value, out string canonical)
    {
        canonical = "";
        try
        {
            var raw = SyncCrypto.FromBase64Url(value);
            if (raw.Length != SyncCrypto.KeySize)
            {
                return false;
            }

            canonical = SyncCrypto.Base64Url(raw);
            return canonical == value;
        }
        catch (FormatException)
        {
            return false;
        }
    }

    private static int? RetryAfterSeconds(HttpResponseMessage response)
    {
        if (response.StatusCode != HttpStatusCode.TooManyRequests || !response.Headers.TryGetValues("Retry-After", out var values))
        {
            return null;
        }

        var text = values.FirstOrDefault();
        if (text is null || !int.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out var seconds) || seconds < 0 || seconds > MaxNonceRetrySeconds)
        {
            return null;
        }

        return seconds;
    }

    private SyncGrant ReadGrant(byte[] body, string name, string? existingRefresh)
    {
        if (!DeviceNames.IsValid(name))
        {
            throw new SyncException(200, "bad-request", "The token response named an invalid device.");
        }

        var parsed = JsonSerializer.Deserialize<TokenDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The token response was empty.");
        if (parsed.TokenType != "DPoP" || parsed.ExpiresIn < 1 || parsed.ExpiresIn > TokenLifetimeLimitSeconds || !IsToken(parsed.AccessToken) || !IsGrantId(parsed.GrantId))
        {
            throw new SyncException(200, "bad-request", "The token response was not valid.");
        }

        var refresh = parsed.RefreshToken ?? existingRefresh;
        if (!IsToken(refresh))
        {
            throw new SyncException(200, "bad-request", "The token response had no refresh token.");
        }

        var now = Now();
        if (now > long.MaxValue - parsed.ExpiresIn)
        {
            throw new SyncException(200, "bad-request", "The token response expiry is not valid.");
        }

        var key = DeviceKey();
        return new SyncGrant
        {
            AccountId = _keys.AccountId,
            Server = _origin,
            Thumbprint = SyncDPoP.Thumbprint(key.X, key.Y),
            AccessToken = parsed.AccessToken!,
            ExpiresAt = now + parsed.ExpiresIn,
            RefreshToken = refresh!,
            GrantId = parsed.GrantId!,
            DeviceName = name,
        };
    }

    private IDeviceKey DeviceKey()
    {
        lock (_keyGate)
        {
            if (_deviceKey is not null)
            {
                return _deviceKey;
            }

            var loaded = _deviceKeys!.LoadOrCreate(_origin);
            if (loaded.Replaced)
            {
                _keyReplaced = true;
            }

            _deviceKey = loaded.Key;
            return _deviceKey;
        }
    }

    private void DropReplacedGrants()
    {
        lock (_keyGate)
        {
            _ = DeviceKey();
            if (!_keyReplaced)
            {
                return;
            }

            _grants!.DeleteForServer(_origin);
            _keyReplaced = false;
        }
    }

    private SyncGrant? CurrentGrant()
    {
        var grant = _grants!.Load(_origin, _keys.AccountId);
        if (grant is null)
        {
            return null;
        }

        if (!GrantMatches(grant))
        {
            _grants.Delete(_origin, _keys.AccountId);
            return null;
        }

        return grant;
    }

    private bool GrantMatches(SyncGrant grant)
    {
        if (!string.Equals(grant.Server, _origin, StringComparison.Ordinal) || grant.Thumbprint.Length != SyncCrypto.KeySize)
        {
            return false;
        }

        var key = DeviceKey();
        return SyncCrypto.FixedTimeEquals(grant.Thumbprint, SyncDPoP.Thumbprint(key.X, key.Y));
    }

    private bool KeyWasReplaced()
    {
        lock (_keyGate)
        {
            _ = DeviceKey();
            return _keyReplaced;
        }
    }

    private async Task<SyncGrant> JoinOrRun(string kind, string? replacing, Func<Task<SyncGrant>> operation, CancellationToken cancellationToken)
    {
        var key = _origin + "|" + SyncCrypto.Hex(_keys.AccountId);
        while (true)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (AuthInFlight.TryGetValue(key, out var existing))
            {
                SyncGrant joined;
                try
                {
                    joined = await existing.Task.WaitAsync(cancellationToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException)
                {
                    throw;
                }
                catch (Exception)
                {
                    if (kind == existing.Kind)
                    {
                        throw;
                    }

                    continue;
                }

                if (kind == "create")
                {
                    if (existing.Kind == "create")
                    {
                        return joined;
                    }

                    continue;
                }

                if (!KeyWasReplaced() && joined.AccessToken != replacing && !Due(joined) && GrantMatches(joined))
                {
                    return joined;
                }

                continue;
            }

            var source = new TaskCompletionSource<SyncGrant>(TaskCreationOptions.RunContinuationsAsynchronously);
            var flight = new AuthFlight(kind, source.Task);
            if (!AuthInFlight.TryAdd(key, flight))
            {
                continue;
            }

            try
            {
                var grant = await operation().ConfigureAwait(false);
                AuthInFlight.TryRemove(new KeyValuePair<string, AuthFlight>(key, flight));
                source.TrySetResult(grant);
                cancellationToken.ThrowIfCancellationRequested();
                return grant;
            }
            catch (Exception ex)
            {
                AuthInFlight.TryRemove(new KeyValuePair<string, AuthFlight>(key, flight));
                source.TrySetException(ex);
                cancellationToken.ThrowIfCancellationRequested();
                throw;
            }
        }
    }

    private void RequireStores()
    {
        if (_deviceKeys is null || _grants is null)
        {
            throw new InvalidOperationException("This client has no account sign-in.");
        }
    }

    private static bool Due(SyncGrant grant)
    {
        var now = Now();
        if (now > long.MaxValue - RefreshWindowSeconds)
        {
            return true;
        }

        return grant.ExpiresAt <= now + RefreshWindowSeconds;
    }

    private static long Now() => DateTimeOffset.UtcNow.ToUnixTimeSeconds();

    private static byte[] DecodeFixed(string text, int size)
    {
        try
        {
            var raw = SyncCrypto.FromBase64Url(text);
            if (raw.Length == size && SyncCrypto.Base64Url(raw) == text)
            {
                return raw;
            }
        }
        catch (FormatException)
        {
        }

        throw new SyncException(200, "bad-request", "The sign-in challenge had a field of the wrong length.");
    }

    private static bool IsToken(string? value)
    {
        if (string.IsNullOrEmpty(value))
        {
            return false;
        }

        try
        {
            var raw = SyncCrypto.FromBase64Url(value);
            return raw.Length == SyncCrypto.KeySize && SyncCrypto.Base64Url(raw) == value;
        }
        catch (FormatException)
        {
            return false;
        }
    }

    private static bool IsGrantId(string? value)
    {
        if (value is null || value.Length != SyncCrypto.IdSize * 2)
        {
            return false;
        }

        foreach (var c in value)
        {
            if (c is < '0' or > 'f' or (> '9' and < 'a'))
            {
                return false;
            }
        }

        return true;
    }

    private static async Task<BufferedBody?> Buffer(HttpContent? content, CancellationToken cancellationToken)
    {
        if (content is null)
        {
            return null;
        }

        var bytes = await content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
        var mediaType = content.Headers.ContentType?.MediaType;
        var charset = content.Headers.ContentType?.CharSet;
        content.Dispose();
        return new BufferedBody(bytes, mediaType, charset);
    }

    private static async Task<string?> ErrorCode(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        var bytes = await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
        var mediaType = response.Content.Headers.ContentType?.MediaType;
        var charset = response.Content.Headers.ContentType?.CharSet;
        response.Content.Dispose();
        var replacement = new ByteArrayContent(bytes);
        if (mediaType is not null)
        {
            replacement.Headers.ContentType = new MediaTypeHeaderValue(mediaType) { CharSet = charset };
        }

        response.Content = replacement;
        if (bytes.Length == 0)
        {
            return null;
        }

        try
        {
            return JsonSerializer.Deserialize<ErrorDto>(bytes, JsonOptions)?.Error;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static StoredRecord ParseStoredRecord(RecordDto record)
    {
        if (record.Salt is null || record.Ciphertext is null || record.Id is null || record.Collection is null || record.Position == 0)
        {
            throw new SyncException(200, "bad-request", "A record was missing a field.");
        }

        return new StoredRecord(record.Collection, record.Id, record.Position, SyncCrypto.FromBase64Url(record.Salt), SyncCrypto.FromBase64Url(record.Ciphertext));
    }

    private static bool IsValidInboxName(string name)
    {
        var byteCount = Encoding.UTF8.GetByteCount(name);
        if (byteCount < 1 || byteCount > InboxNameLimit)
        {
            return false;
        }

        foreach (var rune in name.EnumerateRunes())
        {
            if (rune.Value < 0x20 || rune.Value == 0x7f)
            {
                return false;
            }
        }

        return true;
    }

    private static async Task<byte[]> Read(HttpResponseMessage response, CancellationToken cancellationToken)
    {
        var body = await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
        var offset = body.AsSpan().StartsWith("\uFEFF"u8) ? "\uFEFF"u8.Length : 0;
        while (offset < body.Length && body[offset] is (byte)' ' or (byte)'\t' or (byte)'\r' or (byte)'\n')
        {
            offset++;
        }

        if (offset < body.Length && body[offset] == (byte)'<')
        {
            throw Unreachable(response.StatusCode);
        }

        return body;
    }

    private sealed class DeviceDto
    {
        public string? Id { get; set; }
        public string? Name { get; set; }
        public string? Kind { get; set; }
        public bool Current { get; set; }
        public string? RequestHash { get; set; }
        public string? Thumbprint { get; set; }
        public string? WrapKey { get; set; }
        public string? Mac { get; set; }
        public bool WrapPending { get; set; }
        public long LastSeenAt { get; set; }
        public long LastUsedAt { get; set; }
        public long CreatedAt { get; set; }
    }

    private sealed class DeviceListDto
    {
        public bool Gated { get; set; }
        public int Epoch { get; set; }
        public bool Recovery { get; set; }
        public RecoveryDataDto? RecoveryData { get; set; }
        public long RecoverySetAt { get; set; }
        public List<DeviceDto>? Devices { get; set; }
    }

    private sealed class RecoveryDataDto
    {
        public string? Handle { get; set; }
        public string? Key { get; set; }
        public string? SealKey { get; set; }
        public string? Mac { get; set; }
    }

    private sealed class InfoDto
    {
        public List<string>? Features { get; set; }
        public List<int>? Versions { get; set; }
        public long MaxRecordBytes { get; set; }
        public long MaxFileBytes { get; set; }
        public int MaxWaitSeconds { get; set; }
        public bool Push { get; set; }
        public bool ResumableUpload { get; set; }
    }

    private sealed class UploadDto
    {
        public long Offset { get; set; }
        public bool Done { get; set; }
    }

    private sealed class IdDto
    {
        public string? Id { get; set; }
    }

    private sealed class PositionDto
    {
        public ulong Position { get; set; }
    }

    private sealed class RecordDto
    {
        public string? Collection { get; set; }
        public string? Id { get; set; }
        public ulong Position { get; set; }
        public string? Salt { get; set; }
        public string? Ciphertext { get; set; }
    }

    private sealed class RecordEntryDto
    {
        public string? Collection { get; set; }
        public string? Id { get; set; }
        public ulong Position { get; set; }
    }

    private sealed class RecordPageDto
    {
        public List<RecordEntryDto>? Records { get; set; }
        public string? Next { get; set; }
        public bool More { get; set; }
    }

    private sealed class ChangePageDto
    {
        public List<RecordDto>? Records { get; set; }
        public ulong Next { get; set; }
        public bool More { get; set; }
        public int Inbox { get; set; }
    }

    private sealed class InboxPageDto
    {
        public List<InboxItemDto>? Items { get; set; }
        public string? Next { get; set; }
        public bool More { get; set; }
    }

    private sealed class InboxItemDto
    {
        public string? Id { get; set; }
        public string? Enc { get; set; }
        public string? Ciphertext { get; set; }
        public long ReceivedAt { get; set; }
        public string? Source { get; set; }
        public string? Kind { get; set; }
    }

    private sealed class InboxAttachmentDto
    {
        public string? Name { get; set; }
        public string? Mime { get; set; }
        public string? Data { get; set; }
    }

    private sealed class InboxPlainDto
    {
        public int V { get; set; }
        public string? Text { get; set; }
        public string? Title { get; set; }
        public string? Sender { get; set; }
        public string? Source { get; set; }
        public string? Kind { get; set; }
        public long ReceivedAt { get; set; }
        public List<InboxAttachmentDto>? Attachments { get; set; }
        public string? Save { get; set; }
    }

    private sealed class PairingPageDto
    {
        public List<string>? Messages { get; set; }
    }

    private sealed class ErrorDto
    {
        public string? Error { get; set; }
        public RecordDto? Record { get; set; }
    }

    private sealed class ChallengeDto
    {
        public string? ChallengeId { get; set; }
        public string? ServerKey { get; set; }
        public long ExpiresAt { get; set; }
    }

    private sealed class TokenDto
    {
        [JsonPropertyName("access_token")]
        public string? AccessToken { get; set; }

        [JsonPropertyName("token_type")]
        public string? TokenType { get; set; }

        [JsonPropertyName("expires_in")]
        public int ExpiresIn { get; set; }

        [JsonPropertyName("refresh_token")]
        public string? RefreshToken { get; set; }

        [JsonPropertyName("grant_id")]
        public string? GrantId { get; set; }
    }

    private readonly record struct BufferedBody(byte[] Bytes, string? MediaType, string? Charset);

    private sealed class AuthFlight
    {
        public AuthFlight(string kind, Task<SyncGrant> task)
        {
            Kind = kind;
            Task = task;
        }

        public string Kind { get; }
        public Task<SyncGrant> Task { get; }
    }
}

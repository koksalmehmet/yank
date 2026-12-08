// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Net;
using System.Text;
using System.Text.Json;

namespace Yank.Core;

/// <summary>The entry of the device that made a wrap (unpadded base64url). Macs holds its device mac under the data key of each key of the new chain but the last, by position.</summary>
public sealed record WrapSender(string Thumbprint, string WrapKey, IReadOnlyList<string> Macs, string Name, string Kind);

public sealed record SelfWrap(int Epoch, WrapSender Sender, string Wrapped);

/// <summary>One remaining device in a rotation. The rotating device's own entry has an empty Wrapped and carries its new mac.</summary>
public sealed record RotationWrap(string Id, string WrapKey, string Mac, string Wrapped);

public sealed record RotationRequest(
    int From,
    int To,
    string Remove,
    string Authority,
    RecoveryUpload Recovery,
    WrapSender Sender,
    IReadOnlyList<RotationWrap> Wraps,
    IReadOnlyList<string> Drop);

/// <summary>The recovery data a device uploads, all unpadded base64url.</summary>
public sealed record RecoveryUpload(string Handle, string Key, string SealKey, string Mac, string Blob);

public sealed record RecoveryBlobAnswer(string Account, int Epoch, string Blob);

public sealed partial class SyncClient
{
    public async Task SetWrapKey(byte[] wrapKey, byte[] mac, byte[] reference, CancellationToken cancellationToken)
    {
        var json = "{\"wrapKey\":" + ProtocolJson.String(SyncCrypto.Base64Url(wrapKey))
            + ",\"mac\":" + ProtocolJson.String(SyncCrypto.Base64Url(mac))
            + ",\"ref\":" + ProtocolJson.String(SyncCrypto.Base64Url(reference)) + "}";
        using var response = await Send(HttpMethod.Post, "/v1/devices/wrap-key", Json(json), true, cancellationToken).ConfigureAwait(false);
        await Expect(response, HttpStatusCode.NoContent, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>The wrap of a new key chain that another device made for this one, or null while none waits.</summary>
    public async Task<SelfWrap?> FetchWrap(CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Get, "/v1/devices/self/wrap", null, true, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotFound)
        {
            return null;
        }

        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var dto = JsonSerializer.Deserialize<SelfWrapDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The key wrap was empty.");
        if (dto.Sender is not { Thumbprint: not null, WrapKey: not null, Macs: not null, Name: not null, Kind: not null } sender || dto.Wrapped is null)
        {
            throw new SyncException(200, "bad-request", "The key wrap was missing a field.");
        }

        return new SelfWrap(dto.Epoch, new WrapSender(sender.Thumbprint, sender.WrapKey, sender.Macs, sender.Name, sender.Kind), dto.Wrapped);
    }

    public async Task AcknowledgeWrap(CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Delete, "/v1/devices/self/wrap", null, true, cancellationToken).ConfigureAwait(false);
        await Expect(response, HttpStatusCode.NoContent, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>Approves a device that is pairing: its sign-in key, and the wrap key and mac that a later key change needs.</summary>
    public async Task ApproveDevice(byte[] thumbprint, string name, string kind, byte[] wrapKey, byte[] mac, byte[] requestHash, CancellationToken cancellationToken)
    {
        var json = "{\"thumbprint\":" + ProtocolJson.String(SyncCrypto.Base64Url(thumbprint))
            + ",\"name\":" + ProtocolJson.String(name)
            + ",\"kind\":" + ProtocolJson.String(kind)
            + ",\"requestHash\":" + ProtocolJson.String(SyncCrypto.Base64Url(requestHash))
            + ",\"wrapKey\":" + ProtocolJson.String(SyncCrypto.Base64Url(wrapKey))
            + ",\"mac\":" + ProtocolJson.String(SyncCrypto.Base64Url(mac)) + "}";
        using var response = await Send(HttpMethod.Post, "/v1/devices/approve", Json(json), true, cancellationToken).ConfigureAwait(false);
        await Expect(response, HttpStatusCode.NoContent, cancellationToken).ConfigureAwait(false);
    }

    private static string RecoveryJson(RecoveryUpload upload) =>
        "{\"handle\":" + ProtocolJson.String(upload.Handle)
        + ",\"key\":" + ProtocolJson.String(upload.Key)
        + ",\"sealKey\":" + ProtocolJson.String(upload.SealKey)
        + ",\"mac\":" + ProtocolJson.String(upload.Mac)
        + ",\"blob\":" + ProtocolJson.String(upload.Blob) + "}";

    /// <summary>Stores the first recovery data of an account.</summary>
    public async Task PutRecovery(RecoveryUpload upload, CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Post, "/v1/recovery", Json(RecoveryJson(upload)), true, cancellationToken).ConfigureAwait(false);
        await Expect(response, HttpStatusCode.NoContent, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>Swaps the account's recovery data for data made with a new recovery key. <paramref name="epoch"/> is the account epoch whose key chain the blob seals.</summary>
    public async Task ReplaceRecovery(RecoveryUpload upload, int epoch, CancellationToken cancellationToken)
    {
        var json = RecoveryJson(upload);
        var withEpoch = json[..^1] + ",\"epoch\":" + epoch.ToString(System.Globalization.CultureInfo.InvariantCulture) + "}";
        using var response = await Send(HttpMethod.Post, "/v1/recovery/replace", Json(withEpoch), true, cancellationToken).ConfigureAwait(false);
        await Expect(response, HttpStatusCode.NoContent, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>Switches the account to the next key epoch, removing one device and dropping the ones that cannot take the new key.</summary>
    public async Task Rotate(RotationRequest request, CancellationToken cancellationToken)
    {
        var json = new StringBuilder();
        json.Append("{\"from\":").Append(request.From.ToString(System.Globalization.CultureInfo.InvariantCulture))
            .Append(",\"to\":").Append(request.To.ToString(System.Globalization.CultureInfo.InvariantCulture))
            .Append(",\"remove\":").Append(ProtocolJson.String(request.Remove))
            .Append(",\"authority\":").Append(ProtocolJson.String(request.Authority))
            .Append(",\"recovery\":").Append(RecoveryJson(request.Recovery))
            .Append(",\"sender\":{\"thumbprint\":").Append(ProtocolJson.String(request.Sender.Thumbprint))
            .Append(",\"wrapKey\":").Append(ProtocolJson.String(request.Sender.WrapKey))
            .Append(",\"macs\":").Append(StringArray(request.Sender.Macs))
            .Append(",\"name\":").Append(ProtocolJson.String(request.Sender.Name))
            .Append(",\"kind\":").Append(ProtocolJson.String(request.Sender.Kind)).Append('}')
            .Append(",\"wraps\":[")
            .Append(string.Join(',', request.Wraps.Select(static wrap =>
                "{\"id\":" + ProtocolJson.String(wrap.Id)
                + ",\"wrapKey\":" + ProtocolJson.String(wrap.WrapKey)
                + ",\"mac\":" + ProtocolJson.String(wrap.Mac)
                + ",\"wrapped\":" + ProtocolJson.String(wrap.Wrapped) + "}")))
            .Append("],\"drop\":").Append(StringArray(request.Drop)).Append('}');
        using var response = await Send(HttpMethod.Post, "/v1/account/rotate", Json(json.ToString()), true, cancellationToken).ConfigureAwait(false);
        await Expect(response, HttpStatusCode.NoContent, cancellationToken).ConfigureAwait(false);
    }

    /// <summary>The recovery blob filed under a handle, or null for an unknown handle. Needs no sign-in.</summary>
    public async Task<RecoveryBlobAnswer?> FetchRecoveryBlob(byte[] handle, CancellationToken cancellationToken)
    {
        var json = "{\"handle\":" + ProtocolJson.String(SyncCrypto.Base64Url(handle)) + "}";
        using var response = await Send(HttpMethod.Post, "/v1/recovery/fetch", Json(json), false, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotFound)
        {
            return null;
        }

        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var dto = JsonSerializer.Deserialize<RecoveryBlobDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The recovery answer was empty.");
        if (dto.Account is null || dto.Blob is null)
        {
            throw new SyncException(200, "bad-request", "The recovery answer was missing a field.");
        }

        return new RecoveryBlobAnswer(dto.Account, dto.Epoch, dto.Blob);
    }

    /// <summary>Signs this device in with the recovery key's authority key, which a server accepts from a holder of the recovery key.</summary>
    public async Task SignInWithRecovery(byte[] recoveryAuthorityKey, CancellationToken cancellationToken)
    {
        RequireStores();
        await JoinOrRun("auth", null, () => SignInOrUnknownLocked(_deviceName, CancellationToken.None, null, recoveryAuthorityKey), cancellationToken).ConfigureAwait(false);
    }

    /// <summary>The thumbprint of the key this device signs in with, which an approving device puts in the device list.</summary>
    public byte[] DeviceThumbprint()
    {
        RequireStores();
        var key = DeviceKey();
        return SyncDPoP.Thumbprint(key.X, key.Y);
    }

    private static string StringArray(IEnumerable<string> values) =>
        "[" + string.Join(',', values.Select(ProtocolJson.String)) + "]";

    private sealed class WrapSenderDto
    {
        public string? Thumbprint { get; set; }
        public string? WrapKey { get; set; }
        public List<string>? Macs { get; set; }
        public string? Name { get; set; }
        public string? Kind { get; set; }
    }

    private sealed class SelfWrapDto
    {
        public int Epoch { get; set; }
        public WrapSenderDto? Sender { get; set; }
        public string? Wrapped { get; set; }
    }

    private sealed class RecoveryBlobDto
    {
        public string? Account { get; set; }
        public int Epoch { get; set; }
        public string? Blob { get; set; }
    }
}

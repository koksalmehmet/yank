// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Net;
using System.Text;
using System.Text.Json;

namespace Yank.Core;

/// <summary>One named token that lets something send into this account's inbox.</summary>
public sealed record InboxTokenInfo(string Id, string Name, string Kind);

/// <summary>A token as the server shows it once, right after it is made.</summary>
public sealed record IssuedInboxToken(string Id, string Token);

/// <summary>
/// The "Send to Yank by email" switch is one email token and one webhook token behind a single control.
/// Tokens the person made themselves are never touched by it.
/// </summary>
public static class EmailSwitch
{
    public const string EmailKind = "email";
    public const string WebhookKind = "webhook";
    public const string EmailTokenName = "Email";
    public const string WebhookTokenName = "Send to Yank by email";
    public const string EmailPath = "/v1/inbox/email";

    private const string SendKeyPrefix = "yank-send-key-1:";

    public static bool IsOn(IEnumerable<InboxTokenInfo> tokens) => tokens.Any(static token => token.Kind == EmailKind);

    public static bool Owns(InboxTokenInfo token) =>
        token.Kind == EmailKind || (token.Kind == WebhookKind && token.Name == WebhookTokenName);

    /// <summary>The version 1 send key a webhook token is used through. It carries the inbox public key, which is derived here and never comes from the server.</summary>
    public static string ComposeSendKey(string serverAddress, AccountKeys keys, string token, string name, string kind)
    {
        var json = "{\"server\":" + ProtocolJson.String(serverAddress)
            + ",\"account\":" + ProtocolJson.String(SyncCrypto.Hex(keys.AccountId))
            + ",\"token\":" + ProtocolJson.String(token)
            + ",\"name\":" + ProtocolJson.String(name)
            + ",\"kind\":" + ProtocolJson.String(kind)
            + ",\"inboxKey\":" + ProtocolJson.String(SyncCrypto.Base64Url(keys.InboxPublic)) + "}";
        return SendKeyPrefix + SyncCrypto.Base64Url(Encoding.UTF8.GetBytes(json));
    }
}

/// <summary>The "Save from the browser" switch: one webhook token, which the browser extension is given together with the inbox public key.</summary>
public static class BrowserSwitch
{
    public const string TokenName = "Save from the browser";

    public static bool IsOn(IEnumerable<InboxTokenInfo> tokens) => tokens.Any(Owns);

    public static bool Owns(InboxTokenInfo token) => token.Kind == EmailSwitch.WebhookKind && token.Name == TokenName;
}

public sealed partial class SyncClient
{
    public async Task<IReadOnlyList<InboxTokenInfo>> ListInboxTokens(CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Get, "/v1/inbox/tokens", null, true, cancellationToken).ConfigureAwait(false);
        var body = await Expect(response, HttpStatusCode.OK, cancellationToken).ConfigureAwait(false);
        var list = JsonSerializer.Deserialize<InboxTokenListDto>(body, JsonOptions) ?? throw new SyncException(200, "bad-request", "The token list was empty.");
        var tokens = new List<InboxTokenInfo>();
        foreach (var token in list.Tokens ?? [])
        {
            if (string.IsNullOrEmpty(token.Id) || token.Name is null || string.IsNullOrEmpty(token.Kind))
            {
                throw new SyncException(200, "bad-request", "A token in the list was missing a field.");
            }

            tokens.Add(new InboxTokenInfo(token.Id, token.Name, token.Kind));
        }

        return tokens;
    }

    public async Task<IssuedInboxToken> CreateInboxToken(string name, string kind, CancellationToken cancellationToken)
    {
        var json = "{\"name\":" + ProtocolJson.String(name) + ",\"kind\":" + ProtocolJson.String(kind) + "}";
        using var response = await Send(HttpMethod.Post, "/v1/inbox/tokens", Json(json), true, cancellationToken).ConfigureAwait(false);
        var body = await Expect(response, HttpStatusCode.Created, cancellationToken).ConfigureAwait(false);
        var created = JsonSerializer.Deserialize<IssuedInboxTokenDto>(body, JsonOptions) ?? throw new SyncException(201, "bad-request", "The new token was empty.");
        if (string.IsNullOrEmpty(created.Id) || string.IsNullOrEmpty(created.Token))
        {
            throw new SyncException(201, "bad-request", "The new token was missing a field.");
        }

        return new IssuedInboxToken(created.Id, created.Token);
    }

    public async Task DeleteInboxToken(string id, CancellationToken cancellationToken)
    {
        using var response = await Send(HttpMethod.Delete, "/v1/inbox/tokens/" + id, null, true, cancellationToken).ConfigureAwait(false);
        if (response.StatusCode is HttpStatusCode.NoContent or HttpStatusCode.NotFound)
        {
            return;
        }

        await Throw(response, cancellationToken).ConfigureAwait(false);
    }

    private sealed class InboxTokenDto
    {
        public string? Id { get; set; }
        public string? Name { get; set; }
        public string? Kind { get; set; }
    }

    private sealed class InboxTokenListDto
    {
        public List<InboxTokenDto>? Tokens { get; set; }
    }

    private sealed class IssuedInboxTokenDto
    {
        public string? Id { get; set; }
        public string? Token { get; set; }
    }
}

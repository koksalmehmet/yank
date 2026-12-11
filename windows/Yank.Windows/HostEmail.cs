// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Windows;

/// <summary>What the "Send to Yank by email" switch shows once, right after it makes its tokens.</summary>
internal sealed record EmailKeys(string Address, string EmailToken, string SendKey);

/// <summary>What a change to the inbox tokens leaves behind: the new list, and the keys to show once when a switch was just turned on.</summary>
internal sealed record TokenChange(IReadOnlyList<InboxTokenInfo> Tokens, EmailKeys? Email = null, string? BrowserKey = null);

/// <summary>The "Send to Yank by email" and "Save from the browser" switches. Each makes its tokens together and removes them together.</summary>
internal sealed partial class Host
{
    private const string TurnOnFailed = "Could not turn this on. Try again.";
    private const string TurnOffFailed = "Could not turn this off. Try again.";

    private IReadOnlyList<InboxTokenInfo> _inboxTokens = [];

    public bool EmailOn => EmailSwitch.IsOn(_inboxTokens);
    public bool EmailBusy { get; private set; }

    /// <summary>The inbox tokens that the email switch did not make. They can only be revoked here.</summary>
    public IReadOnlyList<InboxTokenInfo> OtherTokens => _inboxTokens.Where(static token => !EmailSwitch.Owns(token) && !BrowserSwitch.Owns(token)).ToList();

    public bool BrowserOn => BrowserSwitch.IsOn(_inboxTokens);

    /// <summary>The key of the browser switch just turned on. It is shown once and then forgotten.</summary>
    public string? BrowserKeyToShow { get; private set; }

    public void BrowserKeySeen()
    {
        BrowserKeyToShow = null;
        Changed?.Invoke();
    }

    public void TurnOnBrowser()
    {
        if (_client is not { } client || _keys is not { } keys || EmailBusy || !RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        RunEmailChange(async () =>
        {
            var issued = await client.CreateInboxToken(BrowserSwitch.TokenName, EmailSwitch.WebhookKind, CancellationToken.None).ConfigureAwait(false);
            var sendKey = EmailSwitch.ComposeSendKey(SyncLinks.ShortAddress(client.Origin), keys, issued.Token, BrowserSwitch.TokenName, EmailSwitch.WebhookKind);
            return new TokenChange(await client.ListInboxTokens(CancellationToken.None).ConfigureAwait(false), BrowserKey: sendKey);
        }, TurnOnFailed);
    }

    public void TurnOffBrowser()
    {
        if (_client is not { } client || EmailBusy || !RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        RunEmailChange(async () =>
        {
            foreach (var token in (await client.ListInboxTokens(CancellationToken.None).ConfigureAwait(false)).Where(BrowserSwitch.Owns))
            {
                await client.DeleteInboxToken(token.Id, CancellationToken.None).ConfigureAwait(false);
            }

            return new TokenChange(await client.ListInboxTokens(CancellationToken.None).ConfigureAwait(false));
        }, TurnOffFailed);
    }

    /// <summary>The keys of a switch that was just turned on. They are shown once and then forgotten.</summary>
    public EmailKeys? EmailKeysToShow { get; private set; }

    public void EmailKeysSeen()
    {
        EmailKeysToShow = null;
        Changed?.Invoke();
    }

    public void TurnOnEmail()
    {
        if (_client is not { } client || _keys is not { } keys || EmailBusy || !RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        RunEmailChange(async () =>
        {
            var shown = await MakeEmailTokensAsync(client, keys, CancellationToken.None).ConfigureAwait(false);
            return new TokenChange(await client.ListInboxTokens(CancellationToken.None).ConfigureAwait(false), shown);
        }, TurnOnFailed);
    }

    public void TurnOffEmail()
    {
        if (_client is not { } client || EmailBusy || !RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        RunEmailChange(async () =>
        {
            foreach (var token in (await client.ListInboxTokens(CancellationToken.None).ConfigureAwait(false)).Where(EmailSwitch.Owns))
            {
                await client.DeleteInboxToken(token.Id, CancellationToken.None).ConfigureAwait(false);
            }

            return new TokenChange(await client.ListInboxTokens(CancellationToken.None).ConfigureAwait(false));
        }, TurnOffFailed);
    }

    public void RevokeToken(string id, string name)
    {
        if (_client is not { } client || EmailBusy || !RequireUnlocked(SyncLockedMessage))
        {
            return;
        }

        RunEmailChange(async () =>
        {
            await client.DeleteInboxToken(id, CancellationToken.None).ConfigureAwait(false);
            return new TokenChange(await client.ListInboxTokens(CancellationToken.None).ConfigureAwait(false));
        }, $"Could not revoke {name}. Try again.");
    }

    private void RunEmailChange(Func<Task<TokenChange>> change, string failure)
    {
        EmailBusy = true;
        SyncError = "";
        Changed?.Invoke();
        _ = Task.Run(async () =>
        {
            try
            {
                var changed = await change().ConfigureAwait(false);
                _queue.TryEnqueue(() =>
                {
                    _inboxTokens = changed.Tokens;
                    EmailKeysToShow = changed.Email;
                    BrowserKeyToShow = changed.BrowserKey;
                    EmailBusy = false;
                    Changed?.Invoke();
                });
            }
            catch (Exception ex) when (ex is SyncException or HttpRequestException)
            {
                Log.Write("Email", ex);
                _queue.TryEnqueue(() =>
                {
                    EmailBusy = false;
                    SyncError = failure;
                    Changed?.Invoke();
                });
            }
        });
    }

    /// <summary>Makes both tokens or neither: a half-made pair is removed again.</summary>
    private static async Task<EmailKeys> MakeEmailTokensAsync(SyncClient client, AccountKeys keys, CancellationToken token)
    {
        var email = await client.CreateInboxToken(EmailSwitch.EmailTokenName, EmailSwitch.EmailKind, token).ConfigureAwait(false);
        try
        {
            var webhook = await client.CreateInboxToken(EmailSwitch.WebhookTokenName, EmailSwitch.WebhookKind, token).ConfigureAwait(false);
            var address = SyncLinks.ShortAddress(client.Origin);
            var sendKey = EmailSwitch.ComposeSendKey(address, keys, webhook.Token, EmailSwitch.WebhookTokenName, EmailSwitch.WebhookKind);
            return new EmailKeys(address + EmailSwitch.EmailPath, email.Token, sendKey);
        }
        catch (Exception ex) when (ex is SyncException or HttpRequestException)
        {
            Log.Write("Email", ex);
            await client.DeleteInboxToken(email.Id, token).ConfigureAwait(false);
            throw;
        }
    }
}

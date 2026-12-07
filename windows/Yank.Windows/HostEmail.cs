// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Windows;

/// <summary>What the "Send to Yank by email" switch shows once, right after it makes its tokens.</summary>
internal sealed record EmailKeys(string Address, string EmailToken, string SendKey);

/// <summary>The "Send to Yank by email" switch: an email token and a webhook token made and removed together.</summary>
internal sealed partial class Host
{
    private const string TurnOnFailed = "Could not turn this on. Try again.";
    private const string TurnOffFailed = "Could not turn this off. Try again.";

    private IReadOnlyList<InboxTokenInfo> _inboxTokens = [];

    public bool EmailOn => EmailSwitch.IsOn(_inboxTokens);
    public bool EmailBusy { get; private set; }

    /// <summary>The inbox tokens that the email switch did not make. They can only be revoked here.</summary>
    public IReadOnlyList<InboxTokenInfo> OtherTokens => _inboxTokens.Where(static token => !EmailSwitch.Owns(token)).ToList();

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
            var tokens = await client.ListInboxTokens(CancellationToken.None).ConfigureAwait(false);
            return (tokens, shown);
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

            return (await client.ListInboxTokens(CancellationToken.None).ConfigureAwait(false), null);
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
            return (await client.ListInboxTokens(CancellationToken.None).ConfigureAwait(false), null);
        }, $"Could not revoke {name}. Try again.");
    }

    private void RunEmailChange(Func<Task<(IReadOnlyList<InboxTokenInfo> Tokens, EmailKeys? Shown)>> change, string failure)
    {
        EmailBusy = true;
        SyncError = "";
        Changed?.Invoke();
        _ = Task.Run(async () =>
        {
            try
            {
                var (tokens, shown) = await change().ConfigureAwait(false);
                _queue.TryEnqueue(() =>
                {
                    _inboxTokens = tokens;
                    EmailKeysToShow = shown;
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

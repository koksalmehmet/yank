// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.Data.Sqlite;

namespace Yank.Windows;

/// <summary>
/// "Let my phones type here": text a phone dictated arrives as a typed-text notice, and this computer types it where the cursor is.
/// It is a setting of this computer only, off until the person turns it on.
/// </summary>
internal sealed partial class Host
{
    private const string KeyPhonesType = "phonesMayType";
    private const int PhoneWaitSeconds = 25;
    private const int PhoneRetrySeconds = 10;
    private const int PhoneSettleSeconds = 3;

    private int _serverMaxWaitSeconds;
    private bool? _phonesMayType;
    private Task? _phoneWatch;
    private readonly SemaphoreSlim _phoneTyping = new(1, 1);
    private LanListener? _lan;

    /// <summary>Whether phones may type on this computer. Not synced.</summary>
    public bool PhonesMayType => _phonesMayType ??= Database.GetSetting(KeyPhonesType) == "1";

    public void SetPhonesMayType(bool allowed)
    {
        Database.SetSetting(KeyPhonesType, allowed ? "1" : "0");
        _phonesMayType = allowed;
        WatchForPhones();
        UpdateLan();
        Changed?.Invoke();
    }

    private void UpdateLan()
    {
        if (Quitting || AccountRemoved || !PhonesMayType || _client is not { } client || _engine is not { } engine)
        {
            _lan?.Stop();
            return;
        }

        _lan ??= new LanListener(AcceptLanNoticeAsync, Log.Write);
        _lan.Start(new LanIdentity(client.Keys, engine.DeviceId));
    }

    private void StopLan() => _lan?.Stop();

    private void EndLan()
    {
        _lan?.Dispose();
        _lan = null;
    }

    private Task<bool> AcceptLanNoticeAsync(Notice notice, AccountKeys keys, CancellationToken token)
    {
        var done = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var queued = _queue.TryEnqueue(async () =>
        {
            try
            {
                await _phoneTyping.WaitAsync();
                try
                {
                    done.SetResult(await TypeNoticeOnceAsync(notice, keys, token));
                }
                finally
                {
                    _phoneTyping.Release();
                }
            }
            catch (Exception ex)
            {
                Log.Write("PhoneLan", ex);
                done.SetResult(false);
            }
        });
        if (!queued)
        {
            done.SetResult(false);
        }

        return done.Task;
    }

    private bool CanTypePhoneNotice(Notice notice, AccountKeys keys, CancellationToken token, long now) =>
        !token.IsCancellationRequested && !Quitting && !AccountRemoved && PhonesMayType
        && _client is { } client && ReferenceEquals(client.Keys, keys) && ReferenceEquals(_keys, keys)
        && _engine is { } engine && notice.To == SyncCrypto.Hex(engine.DeviceId)
        && notice.Type == Notice.TypedText && !notice.IsExpired(now) && notice.IsFreshTypedText(now);

    private async Task<bool> TypeNoticeOnceAsync(Notice notice, AccountKeys keys, CancellationToken token)
    {
        var now = NowMillis();
        if (!CanTypePhoneNotice(notice, keys, token, now) || notice.Text is not { Length: > 0 } text)
        {
            return false;
        }

        var safeText = WithoutControlCharacters(text);
        if (safeText.Length == 0)
        {
            return false;
        }

        var accountId = SyncCrypto.Hex(keys.AccountId);
        try
        {
            if (Database.PhoneNoticeWasTyped(accountId, notice.Id, now) is { } typed)
            {
                return typed;
            }

            if (await Task.Run(() => UiAutomation.FocusIsPassword()))
            {
                ShowHud("Yank did not type your phone’s text into a password box.", undo: false);
                return false;
            }

            now = NowMillis();
            if (!CanTypePhoneNotice(notice, keys, token, now)
                || !Database.TryClaimPhoneNotice(accountId, notice.Id, notice.Expires, now))
            {
                return false;
            }

            Native.ReleaseModifiers();
            Native.TypeText(safeText);
            Database.MarkPhoneNoticeTyped(accountId, notice.Id);
            return true;
        }
        catch (InvalidOperationException ex)
        {
            Log.Write("PhoneType", ex);
            ShowHud("Yank couldn’t type what your phone sent.", undo: false);
            return false;
        }
        catch (SqliteException ex)
        {
            Log.Write("PhoneType", ex);
            ShowHud("Yank couldn’t keep track of what your phone sent.", undo: false);
            return false;
        }
    }

    /// <summary>
    /// Keeps a request waiting on the server while phones may type, so typed text is known as soon as it is written. Without a waiting
    /// request the next ordinary sync finds it.
    /// </summary>
    private void WatchForPhones()
    {
        if (!PhonesMayType || _engine is not { } engine || _syncCts is not { } cancel || _serverMaxWaitSeconds <= 0 || _phoneWatch is { IsCompleted: false })
        {
            return;
        }

        var generation = _accountGeneration;
        var wait = Math.Min(PhoneWaitSeconds, _serverMaxWaitSeconds);
        var token = cancel.Token;
        _phoneWatch = Task.Run(async () =>
        {
            while (!token.IsCancellationRequested && !Quitting && generation == _accountGeneration && PhonesMayType)
            {
                try
                {
                    if (await engine.WaitForChangeAsync(wait, token).ConfigureAwait(false))
                    {
                        _queue.TryEnqueue(SyncNow);
                        await Task.Delay(TimeSpan.FromSeconds(PhoneSettleSeconds), token).ConfigureAwait(false);
                    }
                }
                catch (OperationCanceledException)
                {
                    return;
                }
                catch (Exception ex) when (ex is SyncException or HttpRequestException or IOException)
                {
                    Log.Write("PhoneWatch", ex);
                    await Task.Delay(TimeSpan.FromSeconds(PhoneRetrySeconds), token).ConfigureAwait(false);
                }
            }
        }, token);
    }

    /// <summary>
    /// Types each text a phone sent to this computer, oldest first. A notice is deleted before its text is typed, so it is typed once at most.
    /// With "Let my phones type here" off, the notice is deleted at once and nothing is typed or kept.
    /// </summary>
    private void TypePhoneText()
    {
        if (_engine is { } engine && _client is { } client && _syncCts is { } run)
        {
            _ = TypePhoneTextAsync(engine, client.Keys, run.Token);
        }
    }

    private async Task TypePhoneTextAsync(SyncEngine engine, AccountKeys keys, CancellationToken token)
    {
        await _phoneTyping.WaitAsync();
        try
        {
            if (token.IsCancellationRequested || Quitting || AccountRemoved)
            {
                return;
            }

            var own = SyncCrypto.Hex(engine.DeviceId);
            var now = NowMillis();
            foreach (var notice in engine.LiveNotices(now).Where(item => item.Type == Notice.TypedText && item.To == own).OrderBy(static item => item.CreatedAt))
            {
                if (token.IsCancellationRequested || Quitting || AccountRemoved)
                {
                    return;
                }

                try
                {
                    engine.DeleteNotice(notice.Id);
                }
                catch (SqliteException ex)
                {
                    Log.Write("PhoneType", ex);
                    if (PhonesMayType)
                    {
                        ShowHud("Yank couldn’t clear what your phone sent, so it did not type it.", undo: false);
                    }

                    continue;
                }

                await TypeNoticeOnceAsync(notice, keys, token);
            }
        }
        catch (SqliteException ex)
        {
            Log.Write("PhoneType", ex);
            ShowHud("Yank couldn’t read what your phone sent.", undo: false);
        }
        finally
        {
            _phoneTyping.Release();
        }
    }

    /// <summary>What a phone sent without the keys it could press: tabs and new lines stay, and every other control character goes.</summary>
    private static string WithoutControlCharacters(string text) =>
        string.Concat(text.Where(static character => !char.IsControl(character) || character is '\t' or '\n'));
}

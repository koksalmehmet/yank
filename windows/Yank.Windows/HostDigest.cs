// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using Microsoft.UI.Xaml;

namespace Yank.Windows;

/// <summary>
/// The morning digest: at the time the person picked, a card built on this computer from what has synced. Each device builds its own,
/// so nothing about it leaves the computer.
/// </summary>
internal sealed partial class Host
{
    private const string KeyDigestShownDay = "digestShownDay";
    private const string KeyDigestDismissedDay = "digestDismissedDay";
    private const int DigestCheckSeconds = 60;
    private const int DigestLateMinutes = 240;
    private const string DigestDayFormat = "yyyy-MM-dd";

    private DispatcherTimer? _digestTimer;
    private string _digestDismissedDay = "";
    private DigestCard? _digestCard;
    private string _digestCardDay = "";

    public bool DigestEnabled => Synced.Digest.Enabled;

    public int DigestMinutes => Synced.Digest.Minutes;

    public void SetDigestEnabled(bool enabled)
    {
        Synced.SetDigest(Synced.Digest with { Enabled = enabled }, NowMillis());
        AfterLocalChange();
    }

    public void SetDigestMinutes(int minutes)
    {
        Synced.SetDigest(Synced.Digest with { Minutes = Math.Clamp(minutes, 0, SyncedSettings.MaxDigestMinutes) }, NowMillis());
        AfterLocalChange();
    }

    private void StartDigestWatch()
    {
        _digestTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(DigestCheckSeconds) };
        _digestTimer.Tick += (_, _) => ShowDigestWhenDue();
        _digestTimer.Start();
    }

    /// <summary>Shows the digest once a day, from the chosen time until a few hours after it. A computer that was asleep at that time shows it when it wakes.</summary>
    private void ShowDigestWhenDue()
    {
        var setting = Synced.Digest;
        var now = DateTime.Now;
        var today = now.ToString(DigestDayFormat, CultureInfo.InvariantCulture);
        var minutesIntoDay = (int)now.TimeOfDay.TotalMinutes;
        if (!setting.Enabled || minutesIntoDay < setting.Minutes || minutesIntoDay >= setting.Minutes + DigestLateMinutes
            || Database.GetSetting(KeyDigestShownDay) == today || Lock.IsLocked)
        {
            return;
        }

        Database.SetSetting(KeyDigestShownDay, today);
        var card = BuildDigest();
        if (!card.IsEmpty)
        {
            ShowDigestCard(card);
        }
    }

    private static string TodayKey() => DateTime.Now.ToString(DigestDayFormat, CultureInfo.InvariantCulture);

    /// <summary>The digest for the top of the panel: from the chosen time each day until it is opened or dismissed. Null when there is nothing to show.</summary>
    private DigestCard? DigestForPanel()
    {
        var setting = Synced.Digest;
        if (!setting.Enabled || (int)DateTime.Now.TimeOfDay.TotalMinutes < setting.Minutes)
        {
            return null;
        }

        _digestDismissedDay = _digestDismissedDay.Length > 0 ? _digestDismissedDay : Database.GetSetting(KeyDigestDismissedDay) ?? "";
        if (_digestDismissedDay == TodayKey())
        {
            return null;
        }

        var today = TodayKey();
        if (_digestCard is null || _digestCardDay != today)
        {
            _digestCard = BuildDigest();
            _digestCardDay = today;
        }

        return _digestCard.IsEmpty ? null : _digestCard;
    }

    /// <summary>Forgets the built digest, so the next time the panel opens it is built again. Run when the library or the notices change.</summary>
    private void ForgetDigest() => _digestCard = null;

    private void DismissDigest()
    {
        _digestDismissedDay = TodayKey();
        Database.SetSetting(KeyDigestDismissedDay, _digestDismissedDay);
        Changed?.Invoke();
    }

    /// <summary>The "digest" command: shows the digest now.</summary>
    private void ShowDigestNow()
    {
        if (!RequireUnlocked("Unlock Yank to see your digest."))
        {
            return;
        }

        var card = BuildDigest();
        if (card.IsEmpty)
        {
            ShowHud("Nothing new since yesterday.", undo: false);
            return;
        }

        ShowDigestCard(card);
    }

    private DigestCard BuildDigest()
    {
        var now = NowMillis();
        var notices = _engine?.LiveNotices(now) ?? Array.Empty<Notice>();
        var today = DateTimeOffset.FromUnixTimeMilliseconds(now).ToLocalTime().Date;
        var copiedToday = Database.ListLiveClips()
            .Where(clip => clip.Kind is "text" or "link" && DateTimeOffset.FromUnixTimeMilliseconds(Timestamps.ToMilliseconds(clip.Changed)).ToLocalTime().Date == today)
            .Select(static clip => clip.Body)
            .ToArray();
        return DigestBuilder.Build(notices, SavedItems.All(), copiedToday, now);
    }

    private void DismissResurfaced(string id)
    {
        if (SavedItems.Dismiss(id) is not null)
        {
            AfterLocalChange();
        }
    }

    private void ShowDigestCard(DigestCard card)
    {
        HidePanels();
        _agentCard.ShowDigest(card);
    }
}

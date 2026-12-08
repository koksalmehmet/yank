// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.ComponentModel;
using System.Globalization;
using System.Text.Json.Nodes;
using Microsoft.UI.Xaml;

namespace Yank.Windows;

/// <summary>Keeping the computer awake: for a time, while an agent runs, or until a program ends.</summary>
internal sealed partial class Host
{
    private const string KeyAwakeLid = "awake.lid";
    private const int HeatCheckSeconds = 30;
    private const string KeyAwakeTellPhone = "awake.tellPhone";
    private const string AwakeFinished = "finished";
    private const string AwakeStalled = "stalled";
    private const int WatchSampleSeconds = 15;
    private const int MinutesPerHour = 60;

    private DispatcherTimer? _awakeTimer;
    private TimeSpan? _awakeFor;
    private DispatcherTimer? _watchTimer;
    private AwakeWatch? _watch;
    private bool _sampling;
    /// <summary>How many coding agents ran when the panel last opened, for the Keep awake row.</summary>
    private int _agentSessions;
    private int _countingAgents;
    private DispatcherTimer? _heatTimer;

    private string _awakeBase = "";

    /// <summary>What keeps the computer awake right now, or empty when nothing does. It says so while a closed lid is allowed.</summary>
    public string AwakeStatus => _awakeBase.Length == 0 ? "" : LidPolicy.IsEngaged ? _awakeBase + " · lid can stay closed on power" : _awakeBase;

    /// <summary>Whether a lid closed on power lets the work go on while the computer is kept awake.</summary>
    public bool LidClosedWorks { get; private set; }

    /// <summary>Whether a phone is told when the watched work ends or stalls.</summary>
    public bool TellPhoneWhenAwakeEnds { get; private set; }

    private void LoadAwakeSettings()
    {
        LidClosedWorks = Database.GetSetting(KeyAwakeLid) == "1";
        TellPhoneWhenAwakeEnds = Database.GetSetting(KeyAwakeTellPhone) == "1";
    }

    /// <summary>Counts the running coding agents off the window's thread, and tells the panel when the count changed.</summary>
    private async Task RefreshAgentSessionsAsync()
    {
        if (Interlocked.CompareExchange(ref _countingAgents, 1, 0) != 0)
        {
            return;
        }

        try
        {
            var count = await Task.Run(static () => Programs.RunningAgents().Count);
            if (count != _agentSessions)
            {
                _agentSessions = count;
                Changed?.Invoke();
            }
        }
        catch (Exception ex) when (ex is Win32Exception or InvalidOperationException)
        {
            Log.Write("Programs", ex);
        }
        finally
        {
            Volatile.Write(ref _countingAgents, 0);
        }
    }

    public void SetLidClosedWorks(bool enabled)
    {
        LidClosedWorks = enabled;
        Database.SetSetting(KeyAwakeLid, enabled ? "1" : "0");
        if (_awakeBase.Length > 0)
        {
            ApplyLidPolicy();
            Changed?.Invoke();
        }
    }

    public void SetTellPhoneWhenAwakeEnds(bool enabled)
    {
        TellPhoneWhenAwakeEnds = enabled;
        Database.SetSetting(KeyAwakeTellPhone, enabled ? "1" : "0");
    }

    /// <summary>Puts the lid setting back when an earlier run of Yank stopped without doing so.</summary>
    private void RestoreLeftoverLid()
    {
        try
        {
            LidPolicy.Restore();
        }
        catch (InvalidOperationException ex)
        {
            Log.Write("Lid", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private void ShowAwakeSettings()
    {
        HidePanels();
        if (WelcomePending)
        {
            _yank.ShowWelcome();
            return;
        }

        Lock.CheckIdleExpiry();
        _yank.ShowAwakeSettings();
    }

    private void KeepAwake(TimeSpan? duration)
    {
        EndAwake();
        _awakeFor = duration;
        if (duration is null)
        {
            BeginAwake("Awake until turned off", keepDisplay: true);
            ShowHud("Awake until turned off.", undo: false);
            return;
        }

        BeginAwake("Awake until " + DateTime.Now.Add(duration.Value).ToString("t", CultureInfo.CurrentCulture), keepDisplay: true);
        var timer = new DispatcherTimer { Interval = duration.Value };
        timer.Tick += (_, _) =>
        {
            EndAwake();
            _notifier.Show("Awake ended", [new ToastAction { Title = "Keep awake", Id = "awake" }, new ToastAction { Title = "Allow sleep", Id = "sleep" }]);
        };
        _awakeTimer = timer;
        timer.Start();
        ShowHud("Awake.", undo: false);
    }

    private void AllowSleep()
    {
        EndAwake();
        ShowHud("Sleep is allowed.", undo: false);
    }

    private async Task KeepAwakeForAgentsAsync()
    {
        HidePanels();
        var agents = await Task.Run(() => Programs.RunningAgents());
        if (agents.Count == 0)
        {
            ShowHud("No agent is running", undo: false);
            return;
        }

        WatchPrograms(new AwakeWatch(Programs.RunningAgents, Programs.AgentLabel(agents), DateTime.UtcNow));
    }

    /// <summary>Keeps the computer awake until the chosen program ends.</summary>
    public void KeepAwakeUntilProgramEnds(RunningProgram program) =>
        WatchPrograms(new AwakeWatch(
            () => Programs.Running().Where(running => running.Key == program.Key).ToArray(),
            program.Name,
            DateTime.UtcNow));

    private void WatchPrograms(AwakeWatch watch)
    {
        EndAwake();
        _watch = watch;
        BeginAwake("Awake while " + watch.Label + " runs", keepDisplay: false);
        if (_watchTimer is null)
        {
            var timer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(WatchSampleSeconds) };
            timer.Tick += (_, _) => _ = SampleWatchAsync();
            _watchTimer = timer;
        }

        _watchTimer.Start();
        ShowHud("Awake while " + watch.Label + " runs.", undo: false);
    }

    private async Task SampleWatchAsync()
    {
        if (_watch is not { } watch || _sampling)
        {
            return;
        }

        _sampling = true;
        try
        {
            var outcome = await Task.Run(() => watch.Sample(DateTime.UtcNow));
            if (!ReferenceEquals(_watch, watch) || outcome == WatchOutcome.Running)
            {
                return;
            }

            if (outcome == WatchOutcome.Finished)
            {
                EndAwake();
            }

            AnnounceWatch(watch, outcome == WatchOutcome.Finished ? AwakeFinished : AwakeStalled);
        }
        catch (Exception ex)
        {
            Log.Write("Awake", ex);
        }
        finally
        {
            _sampling = false;
        }
    }

    /// <summary>Tells the person, here and on their phone, that the watched work ended or has gone quiet.</summary>
    private void AnnounceWatch(AwakeWatch watch, string state)
    {
        var finished = state == AwakeFinished;
        var title = watch.Label + (finished ? " finished" : " stopped answering");
        var ranFor = DateTime.UtcNow - watch.StartedAt;
        var body = finished
            ? "Ran for " + FormatDuration(ranFor) + ". Your computer can sleep now."
            : "No activity for " + FormatDuration(AwakeWatch.StallAfter) + ". Your computer is still awake.";
        _notifier.Show(title, []);
        if (TellPhoneWhenAwakeEnds)
        {
            _ = SendAwakeNoticeAsync(watch, state, title, body);
        }
    }

    private async Task SendAwakeNoticeAsync(AwakeWatch watch, string state, string title, string body)
    {
        if (_engine is not { } engine)
        {
            return;
        }

        var token = _syncCts?.Token ?? CancellationToken.None;
        var started = new DateTimeOffset(watch.StartedAt, TimeSpan.Zero).ToUnixTimeMilliseconds();
        var ended = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var detail = new JsonObject
        {
            ["agent"] = watch.Label,
            ["state"] = state,
            ["startedAt"] = started,
            ["endedAt"] = ended,
        };
        var notice = Notice.Alert(Notice.KeepAwake, SyncCrypto.Hex(engine.DeviceId), null, title, body, detail, ended);
        try
        {
            await Task.Run(() => engine.SendNoticeAsync(notice, alertPhones: true, token), token);
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            Log.Write("Notice", ex);
        }
    }

    private void BeginAwake(string status, bool keepDisplay)
    {
        var flags = Native.EsContinuous | Native.EsSystemRequired;
        Native.SetThreadExecutionState(keepDisplay ? flags | Native.EsDisplayRequired : flags);
        _awakeBase = status;
        ApplyLidPolicy();
        Changed?.Invoke();
    }

    /// <summary>Lets the computer sleep again and puts everything the awake mode changed back.</summary>
    private void EndAwake()
    {
        _awakeTimer?.Stop();
        _awakeTimer = null;
        _watchTimer?.Stop();
        _watch = null;
        Native.SetThreadExecutionState(Native.EsContinuous);
        StopHeatWatch();
        try
        {
            LidPolicy.Restore();
        }
        catch (InvalidOperationException ex)
        {
            Log.Write("Lid", ex);
            if (!Quitting)
            {
                ShowHud(ex.Message, undo: false);
            }
        }

        if (_awakeBase.Length > 0)
        {
            _awakeBase = "";
            Changed?.Invoke();
        }
    }

    /// <summary>While the lid may stay closed, checks every so often that the computer is not hot or on battery saver, and lets the lid close it down when it is.</summary>
    private void StartHeatWatch()
    {
        if (_heatTimer is not null)
        {
            return;
        }

        _heatTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(HeatCheckSeconds) };
        _heatTimer.Tick += (_, _) => ReleaseLidUnderPressure();
        _heatTimer.Start();
    }

    private void StopHeatWatch()
    {
        _heatTimer?.Stop();
        _heatTimer = null;
    }

    private void ReleaseLidUnderPressure()
    {
        if (!LidPolicy.IsEngaged || HeatGuard.Pressure() is not { } reason)
        {
            return;
        }

        StopHeatWatch();
        try
        {
            LidPolicy.Restore();
        }
        catch (InvalidOperationException ex)
        {
            Log.Write("Lid", ex);
        }

        _notifier.Show("Closing the lid will sleep this PC again: " + reason + ".", []);
        Changed?.Invoke();
    }

    private void ApplyLidPolicy()
    {
        try
        {
            if (LidClosedWorks)
            {
                LidPolicy.Engage();
                StartHeatWatch();
            }
            else
            {
                StopHeatWatch();
                LidPolicy.Restore();
            }
        }
        catch (InvalidOperationException ex)
        {
            Log.Write("Lid", ex);
            ShowHud(ex.Message, undo: false);
        }
    }

    private static string FormatDuration(TimeSpan span)
    {
        var minutes = (int)Math.Round(span.TotalMinutes);
        if (minutes < 1)
        {
            return "under a minute";
        }

        if (minutes < MinutesPerHour)
        {
            return minutes.ToString(CultureInfo.InvariantCulture) + (minutes == 1 ? " minute" : " minutes");
        }

        var hours = minutes / MinutesPerHour;
        var rest = minutes % MinutesPerHour;
        var text = hours.ToString(CultureInfo.InvariantCulture) + (hours == 1 ? " hour" : " hours");
        return rest == 0 ? text : text + " " + rest.ToString(CultureInfo.InvariantCulture) + (rest == 1 ? " minute" : " minutes");
    }
}

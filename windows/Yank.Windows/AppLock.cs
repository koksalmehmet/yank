// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media.Animation;
using Windows.Security.Credentials.UI;

namespace Yank.Windows;

internal enum AppLockTimeout
{
    Immediately = 0,
    OneMinute = 60,
    FifteenMinutes = 900,
    OneHour = 3600,
}

internal static class AppLockTimeoutMeta
{
    public const AppLockTimeout Default = AppLockTimeout.FifteenMinutes;

    public static readonly AppLockTimeout[] All =
    [
        AppLockTimeout.Immediately,
        AppLockTimeout.OneMinute,
        AppLockTimeout.FifteenMinutes,
        AppLockTimeout.OneHour,
    ];

    public static string Label(AppLockTimeout timeout) => timeout switch
    {
        AppLockTimeout.Immediately => "Immediately",
        AppLockTimeout.OneMinute => "1 minute",
        AppLockTimeout.FifteenMinutes => "15 minutes",
        AppLockTimeout.OneHour => "1 hour",
        _ => "15 minutes",
    };

    public static AppLockTimeout Parse(string? raw)
    {
        if (int.TryParse(raw, out var seconds))
        {
            foreach (var item in All)
            {
                if ((int)item == seconds)
                {
                    return item;
                }
            }
        }

        return Default;
    }
}

internal sealed class AppLock
{
    private const double RevealInitialOpacity = 0.72;
    private const int RevealDurationMilliseconds = 280;
    private const int ReducedRevealDurationMilliseconds = 100;

    private readonly DispatcherTimer _idleTimer = new();
    private long _lastActivityTicks;
    private Guid? _activeAuthId;

    public AppLock()
    {
        _idleTimer.Tick += (_, _) => CheckIdleExpiry();
    }

    public event Action? Changed;
    public bool IsEnabled { get; private set; }
    public AppLockTimeout Timeout { get; private set; } = AppLockTimeoutMeta.Default;
    public bool IsLocked { get; private set; }
    public bool IsAuthenticating { get; private set; }
    public string? ErrorMessage { get; private set; }
    public int UnlockSequence { get; private set; }
    public long LockGeneration { get; private set; }
    public bool SessionMonitorAvailable { get; private set; } = true;

    private AppLockTimeout EffectiveTimeout =>
        SessionMonitorAvailable ? Timeout : AppLockTimeout.Immediately;

    public void SetSessionMonitorAvailable(bool available)
    {
        if (SessionMonitorAvailable == available)
        {
            return;
        }

        SessionMonitorAvailable = available;
        if (!available && IsEnabled && !IsLocked)
        {
            LockNow();
            return;
        }

        if (available && IsEnabled && !IsLocked)
        {
            ScheduleIdleRelock();
        }
    }

    public void Configure(bool enabled, AppLockTimeout timeout)
    {
        IsEnabled = enabled;
        Timeout = timeout;
        ErrorMessage = null;
        _idleTimer.Stop();
        _lastActivityTicks = 0;
        _activeAuthId = null;
        IsAuthenticating = false;
        LockGeneration++;
        IsLocked = enabled;
        Changed?.Invoke();
    }

    public void ApplySettings(bool enabled, AppLockTimeout timeout)
    {
        var wasEnabled = IsEnabled;
        IsEnabled = enabled;
        Timeout = timeout;
        ErrorMessage = null;

        if (!enabled)
        {
            _activeAuthId = null;
            IsAuthenticating = false;
            LockGeneration++;
            IsLocked = false;
            _lastActivityTicks = 0;
            _idleTimer.Stop();
            Changed?.Invoke();
            return;
        }

        if (!wasEnabled)
        {
            IsLocked = false;
            _lastActivityTicks = Environment.TickCount64;
            ScheduleIdleRelock();
            Changed?.Invoke();
            return;
        }

        if (!IsLocked)
        {
            CheckIdleExpiry();
            if (!IsLocked)
            {
                ScheduleIdleRelock();
            }
        }

        Changed?.Invoke();
    }

    public void LockNow()
    {
        if (!IsEnabled)
        {
            return;
        }

        LockGeneration++;
        _activeAuthId = null;
        IsAuthenticating = false;
        IsLocked = true;
        _lastActivityTicks = 0;
        ErrorMessage = null;
        _idleTimer.Stop();
        Changed?.Invoke();
    }

    public void LockIfImmediate()
    {
        if (!IsEnabled || EffectiveTimeout != AppLockTimeout.Immediately || IsAuthenticating)
        {
            return;
        }

        LockNow();
    }

    public void CheckIdleExpiry()
    {
        if (!IsEnabled || IsLocked || IsAuthenticating || EffectiveTimeout == AppLockTimeout.Immediately)
        {
            return;
        }

        if (_lastActivityTicks == 0)
        {
            LockNow();
            return;
        }

        var elapsedMs = Environment.TickCount64 - _lastActivityTicks;
        if (elapsedMs < 0 || elapsedMs >= (long)EffectiveTimeout * 1000L)
        {
            LockNow();
        }
    }

    public void RecordActivity()
    {
        if (!IsEnabled || IsLocked)
        {
            return;
        }

        _lastActivityTicks = Environment.TickCount64;
        ScheduleIdleRelock();
    }

    public async Task<bool> UnlockAsync(nint windowHandle, string reason = "Unlock Yank")
    {
        if (!IsEnabled)
        {
            IsLocked = false;
            return true;
        }

        CheckIdleExpiry();
        if (!IsLocked)
        {
            RecordActivity();
            return true;
        }

        if (IsAuthenticating)
        {
            return false;
        }

        if (windowHandle == 0)
        {
            ErrorMessage = "Could not verify your identity.";
            Changed?.Invoke();
            return false;
        }

        var startGeneration = LockGeneration;
        var requestId = Guid.NewGuid();
        _activeAuthId = requestId;
        IsAuthenticating = true;
        ErrorMessage = null;
        Changed?.Invoke();
        try
        {
            var availability = await UserConsentVerifier.CheckAvailabilityAsync();
            if (!IsEnabled || LockGeneration != startGeneration || _activeAuthId != requestId)
            {
                return false;
            }

            if (availability != UserConsentVerifierAvailability.Available)
            {
                ErrorMessage = availability == UserConsentVerifierAvailability.DeviceNotPresent
                    ? "Set up Windows Hello or a PIN in Windows Settings to unlock Yank."
                    : "Windows Hello verification is unavailable.";
                return false;
            }

            var result = await UserConsentVerifierInterop.RequestVerificationForWindowAsync(windowHandle, reason);
            if (!IsEnabled || LockGeneration != startGeneration || _activeAuthId != requestId)
            {
                return false;
            }

            switch (result)
            {
                case UserConsentVerificationResult.Verified:
                    IsLocked = false;
                    ErrorMessage = null;
                    _lastActivityTicks = Environment.TickCount64;
                    UnlockSequence++;
                    ScheduleIdleRelock();
                    return true;
                case UserConsentVerificationResult.Canceled:
                    return false;
                case UserConsentVerificationResult.DeviceNotPresent:
                case UserConsentVerificationResult.NotConfiguredForUser:
                    ErrorMessage = "Set up Windows Hello or a PIN in Windows Settings to unlock Yank.";
                    return false;
                default:
                    Log.Write("AppLock", new InvalidOperationException("Windows Hello verification returned " + result + "."));
                    ErrorMessage = "Could not verify your identity.";
                    return false;
            }
        }
        catch (Exception ex)
        {
            Log.Write("AppLock", ex);
            if (LockGeneration == startGeneration && _activeAuthId == requestId)
            {
                ErrorMessage = "Could not verify your identity.";
            }

            return false;
        }
        finally
        {
            if (_activeAuthId == requestId)
            {
                _activeAuthId = null;
                IsAuthenticating = false;
                Changed?.Invoke();
            }
        }
    }

    public Task<bool> AuthenticateToDisableAsync(nint windowHandle)
    {
        CheckIdleExpiry();
        if (!IsLocked)
        {
            return Task.FromResult(true);
        }

        return UnlockAsync(windowHandle, "Turn off Lock Yank");
    }

    public void Stop() => _idleTimer.Stop();

    public static void PlayReveal(UIElement target)
    {
        var durationMs = Motion.Effects ? RevealDurationMilliseconds : ReducedRevealDurationMilliseconds;
        target.Opacity = RevealInitialOpacity;
        var animation = new DoubleAnimation
        {
            From = RevealInitialOpacity,
            To = 1,
            Duration = new Duration(TimeSpan.FromMilliseconds(durationMs)),
            EasingFunction = new QuadraticEase { EasingMode = EasingMode.EaseOut },
        };
        Storyboard.SetTarget(animation, target);
        Storyboard.SetTargetProperty(animation, "Opacity");
        var board = new Storyboard();
        board.Children.Add(animation);
        board.Begin();
    }

    private void ScheduleIdleRelock()
    {
        _idleTimer.Stop();
        if (!IsEnabled || IsLocked || EffectiveTimeout == AppLockTimeout.Immediately)
        {
            return;
        }

        var timeoutMs = (long)EffectiveTimeout * 1000L;
        var elapsedMs = _lastActivityTicks == 0 ? 0 : Math.Max(0, Environment.TickCount64 - _lastActivityTicks);
        var remainingMs = Math.Max(100, timeoutMs - elapsedMs);
        _idleTimer.Interval = TimeSpan.FromMilliseconds(remainingMs);
        _idleTimer.Start();
    }
}

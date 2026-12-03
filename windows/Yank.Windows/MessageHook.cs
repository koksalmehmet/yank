// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;

namespace Yank.Windows;

internal sealed class MessageHook
{
    private const int SessionMonitorRetrySeconds = 5;
    private const int ActivationWaitSeconds = 2;

    private readonly nint _hwnd;
    private readonly Host _host;
    private readonly Native.WindowProcedure _procedure;
    private readonly nint _previous;
    private readonly EventWaitHandle _show;
    private readonly DispatcherQueue _queue;
    private readonly Thread _wait;
    private Timer? _sessionRetryTimer;
    private bool _sessionRegistered;
    private bool _stopped;

    public MessageHook(nint hwnd, Host host, DispatcherQueue queue)
    {
        _hwnd = hwnd;
        _host = host;
        _queue = queue;
        _procedure = WndProc;
        _previous = Native.SetWindowLongPtr(hwnd, Native.GwlpWndProc, Marshal.GetFunctionPointerForDelegate(_procedure));
        if (!Native.AddClipboardFormatListener(hwnd))
        {
            Log.Write("Clipboard", new InvalidOperationException("Clipboard changes will not be captured (" + Marshal.GetLastWin32Error() + ")."));
        }

        RegisterSessionNotification();

        _show = new EventWaitHandle(false, EventResetMode.AutoReset, "Local\\Yank.Windows.Show");
        _wait = new Thread(WaitForShow) { IsBackground = true, Name = "Yank.Show" };
        _wait.Start();
    }

    public nint Handle => _hwnd;

    public void Stop()
    {
        _stopped = true;
        _sessionRetryTimer?.Dispose();
        _sessionRetryTimer = null;
        if (_sessionRegistered)
        {
            Native.WTSUnRegisterSessionNotification(_hwnd);
            _sessionRegistered = false;
        }
        Native.RemoveClipboardFormatListener(_hwnd);
        if (_previous != 0)
        {
            Native.SetWindowLongPtr(_hwnd, Native.GwlpWndProc, _previous);
        }

        _show.Set();
    }

    private void RegisterSessionNotification()
    {
        if (_stopped || _sessionRegistered)
        {
            return;
        }

        if (Native.WTSRegisterSessionNotification(_hwnd, Native.NotifyForThisSession))
        {
            _sessionRegistered = true;
            _sessionRetryTimer?.Dispose();
            _sessionRetryTimer = null;
            _host.Lock.SetSessionMonitorAvailable(true);
            return;
        }

        Log.Write("AppLock", new InvalidOperationException("Session lock notifications could not register (" + Marshal.GetLastWin32Error() + ")."));
        _host.Lock.SetSessionMonitorAvailable(false);
        _sessionRetryTimer ??= new Timer(
            _ => _queue.TryEnqueue(RegisterSessionNotification),
            null,
            TimeSpan.FromSeconds(SessionMonitorRetrySeconds),
            TimeSpan.FromSeconds(SessionMonitorRetrySeconds));
    }

    private void WaitForShow()
    {
        while (_show.WaitOne())
        {
            if (_host.Quitting)
            {
                return;
            }

            var text = ReadActivation();
            if (!_queue.TryEnqueue(() => _host.HandleActivation(text)))
            {
                return;
            }
        }
    }

    private static string ReadActivation()
    {
        using var gate = new Mutex(false, "Local\\Yank.Windows.Args");
        var acquired = false;
        try
        {
            try
            {
                acquired = gate.WaitOne(TimeSpan.FromSeconds(ActivationWaitSeconds));
            }
            catch (AbandonedMutexException)
            {
                acquired = true;
            }

            if (!acquired)
            {
                Log.Write("Activation", new InvalidOperationException("The activation note was left locked."));
                return "";
            }

            try
            {
                if (!File.Exists(Paths.ActivateFile))
                {
                    return "";
                }

                var text = File.ReadAllText(Paths.ActivateFile);
                File.Delete(Paths.ActivateFile);
                return text;
            }
            catch (Exception ex)
            {
                Log.Write("Activation", ex);
                return "";
            }
        }
        finally
        {
            if (acquired)
            {
                gate.ReleaseMutex();
            }
        }
    }

    private nint WndProc(nint hwnd, uint message, nint wParam, nint lParam)
    {
        if (message == Native.WmHotkey)
        {
            _host.OnHotkey((int)wParam);
            return 0;
        }

        if (message == Native.WmClipboardUpdate)
        {
            _host.OnClipboard();
            return 0;
        }

        if (message == Native.WmWtsSessionChange
            && (int)wParam is Native.WtsSessionLock or Native.WtsSessionLogoff or Native.WtsConsoleDisconnect or Native.WtsRemoteDisconnect)
        {
            _host.LockNow();
            return 0;
        }

        if (message == Native.WmPowerBroadcast && (int)wParam == Native.PbtApmSuspend)
        {
            _host.LockNow();
            return 0;
        }

        if (message == Native.TrayCallback)
        {
            _host.OnTray((int)lParam);
            return 0;
        }

        return Native.CallWindowProc(_previous, hwnd, message, wParam, lParam);
    }
}

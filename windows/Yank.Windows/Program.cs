// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using System.Threading;

namespace Yank.Windows;

public static class Program
{
    private const int SignalAttempts = 20;
    private const int SignalWaitMilliseconds = 100;
    private const int ActivationWaitSeconds = 2;
    private static Mutex? _instance;

    [STAThread]
    public static void Main(string[] args)
    {
        _instance = new Mutex(true, "Local\\Yank.Windows", out var owner);
        if (!owner)
        {
            Signal(args);
            return;
        }

        WinRT.ComWrappersSupport.InitializeComWrappers();
        Application.Start(new ApplicationInitializationCallback(_ =>
        {
            var context = new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread());
            SynchronizationContext.SetSynchronizationContext(context);
            new App(args);
        }));
    }

    private static void Signal(string[] args)
    {
        var directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Yank");
        Directory.CreateDirectory(directory);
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
                throw new InvalidOperationException("Yank is already running and did not accept the request.");
            }

            File.WriteAllText(Path.Combine(directory, "activate.txt"), string.Join("\n", args));
        }
        finally
        {
            if (acquired)
            {
                gate.ReleaseMutex();
            }
        }

        for (var attempt = 0; attempt < SignalAttempts; attempt++)
        {
            try
            {
                using var handle = EventWaitHandle.OpenExisting("Local\\Yank.Windows.Show");
                handle.Set();
                return;
            }
            catch (WaitHandleCannotBeOpenedException)
            {
                Thread.Sleep(SignalWaitMilliseconds);
            }
        }

        throw new InvalidOperationException("Yank is already running and did not answer.");
    }
}

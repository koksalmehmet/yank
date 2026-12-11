// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Windows.UI.ViewManagement;

namespace Yank.Windows;

internal sealed class App : Application
{
    private readonly string[] _args;

    public App(string[] args)
    {
        _args = args;
        UnhandledException += (_, eventArgs) =>
        {
            Log.Write("App", eventArgs.Exception);
            eventArgs.Handled = true;
        };
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var settings = new UISettings();
        Motion.Refresh();
        var background = settings.GetColorValue(UIColorType.Background);
        Theme.Apply(background.R + background.G + background.B < Metrics.DarkChannelSum);
        try
        {
            Resources["SystemAccentColor"] = Theme.Highlight.Color;
            Resources["ContentControlThemeFontFamily"] = Theme.Sans;
            Resources["SystemControlFocusVisualPrimaryBrush"] = Theme.Highlight;
            Resources["SystemControlFocusVisualSecondaryBrush"] = Theme.Canvas;
        }
        catch (Exception ex)
        {
            Log.Write("Accent", ex);
        }

        Host.Shared.Start(_args, settings);
    }
}

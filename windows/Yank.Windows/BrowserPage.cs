// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;

namespace Yank.Windows;

/// <summary>The address and title of the page in a browser window, read through UI Automation, the public accessibility interface of Windows.</summary>
internal sealed record BrowserPageInfo(string Address, string Title);

internal static class BrowserPage
{
    private const int ControlTypePropertyId = 30003;
    private const int ValueValuePropertyId = 30045;
    private const int EditControlTypeId = 50004;
    private const int DescendantsScope = 4;
    private const int MaxEdits = 12;
    private const string DefaultScheme = "https://";
    private static readonly string[] TitleSeparators = [" - ", " \u2013 ", " \u2014 "];

    private static readonly HashSet<string> Browsers = new(StringComparer.OrdinalIgnoreCase)
    {
        "chrome", "msedge", "firefox", "brave", "opera", "vivaldi",
    };

    public static bool IsBrowser(nint hwnd) => Browsers.Contains(Path.GetFileNameWithoutExtension(Native.ExecutableOf(hwnd)));

    /// <summary>The page shown in the browser window, or null when the window does not give its address.</summary>
    public static Task<BrowserPageInfo?> ReadAsync(nint hwnd) => Task.Run(() => Read(hwnd));

    private static BrowserPageInfo? Read(nint hwnd)
    {
        try
        {
            var automation = UiAutomation.Create();
            if (automation.ElementFromHandle(hwnd, out var window) < 0)
            {
                return null;
            }

            object editType = EditControlTypeId;
            if (automation.CreatePropertyCondition(ControlTypePropertyId, editType, out var isEdit) < 0
                || window.FindAll(DescendantsScope, isEdit, out var edits) < 0
                || edits.GetLength(out var count) < 0)
            {
                return null;
            }

            for (var index = 0; index < Math.Min(count, MaxEdits); index++)
            {
                if (edits.GetElement(index, out var edit) >= 0
                    && edit.GetCurrentPropertyValue(ValueValuePropertyId, out var value) >= 0
                    && value is string text
                    && AddressOf(text) is { } address)
                {
                    return new BrowserPageInfo(address, TitleOf(Native.WindowTitle(hwnd), address));
                }
            }

            return null;
        }
        catch (Exception ex) when (ex is COMException or InvalidCastException or InvalidOperationException)
        {
            Log.Write("BrowserPage", ex);
            return null;
        }
    }

    /// <summary>A browser may show an address without its scheme. The first edit box whose text reads as a web address is the address bar.</summary>
    private static string? AddressOf(string text)
    {
        var trimmed = text.Trim();
        if (trimmed.Length == 0 || trimmed.Any(char.IsWhiteSpace))
        {
            return null;
        }

        var candidate = trimmed.Contains("://", StringComparison.Ordinal) ? trimmed : DefaultScheme + trimmed;
        return Uri.TryCreate(candidate, UriKind.Absolute, out var uri) && (uri.Scheme is "http" or "https") && uri.Host.Contains('.', StringComparison.Ordinal) ? candidate : null;
    }

    /// <summary>A browser's window title ends with the browser's own name. The page title is what comes before it.</summary>
    private static string TitleOf(string windowTitle, string address)
    {
        var cut = TitleSeparators.Select(separator => windowTitle.LastIndexOf(separator, StringComparison.Ordinal)).Max();
        var title = (cut > 0 ? windowTitle[..cut] : windowTitle).Trim();
        return title.Length > 0 ? title : address;
    }
}

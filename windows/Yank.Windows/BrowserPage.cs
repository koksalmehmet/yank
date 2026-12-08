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
    private static readonly Guid AutomationClass = new("ff48dba4-60ef-4201-aa87-54103eef594e");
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
            var automation = (IUIAutomation)Activator.CreateInstance(Type.GetTypeFromCLSID(AutomationClass, throwOnError: true)!)!;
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

    [ComImport]
    [Guid("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomation
    {
        [PreserveSig]
        int CompareElements();

        [PreserveSig]
        int CompareRuntimeIds();

        [PreserveSig]
        int GetRootElement();

        [PreserveSig]
        int ElementFromHandle(nint hwnd, out IUIAutomationElement element);

        [PreserveSig]
        int ElementFromPoint();

        [PreserveSig]
        int GetFocusedElement();

        [PreserveSig]
        int GetRootElementBuildCache();

        [PreserveSig]
        int ElementFromHandleBuildCache();

        [PreserveSig]
        int ElementFromPointBuildCache();

        [PreserveSig]
        int GetFocusedElementBuildCache();

        [PreserveSig]
        int CreateTreeWalker();

        [PreserveSig]
        int GetControlViewWalker();

        [PreserveSig]
        int GetContentViewWalker();

        [PreserveSig]
        int GetRawViewWalker();

        [PreserveSig]
        int GetRawViewCondition();

        [PreserveSig]
        int GetControlViewCondition();

        [PreserveSig]
        int GetContentViewCondition();

        [PreserveSig]
        int CreateCacheRequest();

        [PreserveSig]
        int CreateTrueCondition();

        [PreserveSig]
        int CreateFalseCondition();

        [PreserveSig]
        int CreatePropertyCondition(int propertyId, [MarshalAs(UnmanagedType.Struct)] object value, out IUIAutomationCondition condition);
    }

    [ComImport]
    [Guid("d22108aa-8ac5-49a5-837b-37bbb3d7591e")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationElement
    {
        [PreserveSig]
        int SetFocus();

        [PreserveSig]
        int GetRuntimeId();

        [PreserveSig]
        int FindFirst();

        [PreserveSig]
        int FindAll(int scope, IUIAutomationCondition condition, out IUIAutomationElementArray elements);

        [PreserveSig]
        int FindFirstBuildCache();

        [PreserveSig]
        int FindAllBuildCache();

        [PreserveSig]
        int BuildUpdatedCache();

        [PreserveSig]
        int GetCurrentPropertyValue(int propertyId, [MarshalAs(UnmanagedType.Struct)] out object value);
    }

    [ComImport]
    [Guid("14314595-b4bc-4055-95f2-58f2e42c9855")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationElementArray
    {
        [PreserveSig]
        int GetLength(out int length);

        [PreserveSig]
        int GetElement(int index, out IUIAutomationElement element);
    }

    [ComImport]
    [Guid("352ffba8-0973-437c-a61f-f64cafd81df9")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IUIAutomationCondition
    {
    }
}

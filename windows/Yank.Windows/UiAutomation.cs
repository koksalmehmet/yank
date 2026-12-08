// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;

namespace Yank.Windows;

/// <summary>UI Automation, the public accessibility interface of Windows: only the calls Yank makes, declared in the order the interfaces list them.</summary>
internal static class UiAutomation
{
    private const int ControlTypePropertyId = 30003;
    private const int NamePropertyId = 30005;
    private const int ClassNamePropertyId = 30012;
    private const int IsPasswordPropertyId = 30019;
    private const int EditControlTypeId = 50004;
    private const string TerminalWord = "terminal";
    private static readonly string[] TerminalClasses = ["ConsoleWindowClass", "CASCADIA_HOSTING_WINDOW_CLASS", "PseudoConsoleWindow", "TermControl", "mintty", "VirtualConsoleClass"];
    private static readonly Guid AutomationClass = new("ff48dba4-60ef-4201-aa87-54103eef594e");

    public static IUIAutomation Create() => (IUIAutomation)Activator.CreateInstance(Type.GetTypeFromCLSID(AutomationClass, throwOnError: true)!)!;

    /// <summary>
    /// Whether the control that has the keyboard focus is a terminal: a console window, or the text box of a terminal inside another
    /// program, such as an editor's terminal pane. Ctrl+C stops what is running in one. False when Windows does not say.
    /// </summary>
    public static bool FocusIsTerminal()
    {
        try
        {
            if (Create().GetFocusedElement(out var focused) < 0)
            {
                return false;
            }

            if (TerminalClasses.Contains(TextOf(focused, ClassNamePropertyId), StringComparer.OrdinalIgnoreCase))
            {
                return true;
            }

            return focused.GetCurrentPropertyValue(ControlTypePropertyId, out var type) >= 0
                && type is EditControlTypeId
                && TextOf(focused, NamePropertyId).Contains(TerminalWord, StringComparison.OrdinalIgnoreCase);
        }
        catch (Exception ex) when (ex is COMException or InvalidCastException or InvalidOperationException)
        {
            Log.Write("UiAutomation", ex);
            return false;
        }
    }

    private static string TextOf(IUIAutomationElement element, int propertyId) =>
        element.GetCurrentPropertyValue(propertyId, out var value) >= 0 && value is string text ? text : "";

    /// <summary>Whether the control that has the keyboard focus is a password box. False when Windows does not say.</summary>
    public static bool FocusIsPassword()
    {
        try
        {
            return Create().GetFocusedElement(out var focused) >= 0
                && focused.GetCurrentPropertyValue(IsPasswordPropertyId, out var value) >= 0
                && value is true;
        }
        catch (Exception ex) when (ex is COMException or InvalidCastException or InvalidOperationException)
        {
            Log.Write("UiAutomation", ex);
            return false;
        }
    }

    [ComImport]
    [Guid("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IUIAutomation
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
        int GetFocusedElement(out IUIAutomationElement element);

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
    internal interface IUIAutomationElement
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
    internal interface IUIAutomationElementArray
    {
        [PreserveSig]
        int GetLength(out int length);

        [PreserveSig]
        int GetElement(int index, out IUIAutomationElement element);
    }

    [ComImport]
    [Guid("352ffba8-0973-437c-a61f-f64cafd81df9")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IUIAutomationCondition
    {
    }
}

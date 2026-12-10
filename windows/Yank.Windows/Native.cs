// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using System.Text;

namespace Yank.Windows;

internal static class Native
{
    public const int WmHotkey = 0x0312;
    public const int WmClipboardUpdate = 0x031D;
    public const int WmWtsSessionChange = 0x02B1;
    public const int WmPowerBroadcast = 0x0218;
    public const int PbtApmSuspend = 0x0004;
    public const int WtsConsoleDisconnect = 0x2;
    public const int WtsRemoteDisconnect = 0x4;
    public const int WtsSessionLogoff = 0x6;
    public const int WtsSessionLock = 0x7;
    public const uint NotifyForThisSession = 0;
    public const int WmLButtonUp = 0x0202;
    public const int WmLButtonDblClk = 0x0203;
    public const int WmRButtonUp = 0x0205;
    public const int WmContextMenu = 0x007B;
    public const int GwlpWndProc = -4;
    public const int GwlExStyle = -20;
    public const int WsExToolWindow = 0x00000080;
    public const int WsExNoActivate = 0x08000000;
    public const int WsExAppWindow = 0x00040000;
    public const uint ModAlt = 0x0001;
    public const uint ModControl = 0x0002;
    public const uint ModShift = 0x0004;
    public const uint ModWin = 0x0008;
    public const uint ModNoRepeat = 0x4000;
    public const uint NimAdd = 0;
    public const uint NimModify = 1;
    public const uint NimDelete = 2;
    public const uint NifMessage = 0x1;
    public const uint NifIcon = 0x2;
    public const uint NifTip = 0x4;
    public const int TrayCallback = 0x8001;
    public const uint CfUnicodeText = 13;
    public const uint CfHdrop = 15;
    public const uint CfDib = 8;
    public const int VkMenu = 0x12;
    public const int VkControl = 0x11;
    public const int VkShift = 0x10;
    public const int VkSpace = 0x20;
    public const int VkReturn = 0x0D;
    public const int VkEscape = 0x1B;
    public const int VkV = 0x56;
    public const int VkC = 0x43;
    private const uint KeyEventUnicode = 0x0004;
    private const int TypeBatch = 512;
    public const int VkLeftWin = 0x5B;
    public const int VkRightWin = 0x5C;
    private const int KeyDownBit = 0x8000;
    public const int VkOemComma = 0xBC;
    public const uint KeyEventKeyUp = 0x0002;
    public const uint InputKeyboard = 1;
    public const uint ProcessQueryLimited = 0x1000;
    public const uint MonitorDefaultToNearest = 2;
    public const uint GmemMoveable = 0x0002;
    public const uint GmemZeroInit = 0x0040;
    private const uint GmemMoveableZeroed = GmemMoveable | GmemZeroInit;
    private const int ClipboardFlagBytes = 4;
    private const string ExcludeMonitorFormat = "ExcludeClipboardContentFromMonitorProcessing";
    private const string ViewerIgnoreFormat = "Clipboard Viewer Ignore";
    private const string HistoryFormat = "CanIncludeInClipboardHistory";
    private const string CloudFormat = "CanUploadToCloudClipboard";
    public const uint EsContinuous = 0x80000000;
    public const uint EsSystemRequired = 0x00000001;
    public const uint EsDisplayRequired = 0x00000002;
    public const int DwmCornerPreference = 33;
    public const int DwmCornerRound = 2;
    public const int IconSize = Mark.TraySize;
    private const int ChannelMax = 255;
    private const int PausedMarkPercent = 40;
    private const int PercentMax = 100;
    private const uint ShgfiIcon = 0x000000100;
    private const uint ShgfiSmallIcon = 0x000000001;
    private const uint ShgfiUseFileAttributes = 0x000000010;
    private const uint FileAttributeNormal = 0x80;
    private const uint FileAttributeDirectory = 0x10;
    private static bool _loggedIcon;
    private static bool _loggedProcess;

    public delegate nint WindowProcedure(nint hwnd, uint msg, nint wParam, nint lParam);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", SetLastError = true)]
    public static extern nint SetWindowLongPtr(nint hwnd, int index, nint value);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW", SetLastError = true)]
    public static extern nint GetWindowLongPtr(nint hwnd, int index);

    [DllImport("user32.dll", EntryPoint = "CallWindowProcW")]
    public static extern nint CallWindowProc(nint previous, nint hwnd, uint msg, nint wParam, nint lParam);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool RegisterHotKey(nint hwnd, int id, uint modifiers, uint key);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UnregisterHotKey(nint hwnd, int id);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool AddClipboardFormatListener(nint hwnd);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool RemoveClipboardFormatListener(nint hwnd);

    [DllImport("user32.dll")]
    public static extern nint GetForegroundWindow();

    [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "GetWindowTextW")]
    private static extern int GetWindowText(nint hwnd, [Out] char[] text, int maxCount);

    [DllImport("user32.dll", EntryPoint = "GetWindowTextLengthW")]
    private static extern int GetWindowTextLength(nint hwnd);

    /// <summary>The title of a window, or empty when it has none.</summary>
    public static string WindowTitle(nint hwnd)
    {
        var length = GetWindowTextLength(hwnd);
        if (length <= 0)
        {
            return "";
        }

        var buffer = new char[length + 1];
        return new string(buffer, 0, Math.Max(0, GetWindowText(hwnd, buffer, buffer.Length)));
    }

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(nint hwnd, out uint processId);

    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentThreadId();

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern nint OpenProcess(uint access, bool inherit, uint processId);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool QueryFullProcessImageName(nint process, uint flags, char[] buffer, ref uint size);

    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(nint handle);

    [StructLayout(LayoutKind.Sequential)]
    private struct IoCounters
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetProcessIoCounters(nint process, out IoCounters counters);

    public static ulong? ProcessIoBytes(int processId)
    {
        var process = OpenProcess(ProcessQueryLimited, false, (uint)processId);
        if (process == 0)
        {
            return null;
        }

        try
        {
            return GetProcessIoCounters(process, out var counters) ? counters.ReadTransferCount + counters.WriteTransferCount + counters.OtherTransferCount : null;
        }
        finally
        {
            CloseHandle(process);
        }
    }

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(nint hwnd);

    [DllImport("user32.dll")]
    private static extern bool IsWindow(nint hwnd);

    [DllImport("user32.dll")]
    private static extern bool AttachThreadInput(uint attach, uint attachTo, bool attachFlag);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint count, INPUT[] inputs, int size);

    [DllImport("user32.dll")]
    public static extern bool GetCursorPos(out POINT point);

    [DllImport("user32.dll")]
    private static extern nint MonitorFromPoint(POINT point, uint flags);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool GetMonitorInfo(nint monitor, ref MONITORINFO info);

    [DllImport("shcore.dll")]
    private static extern int GetDpiForMonitor(nint monitor, int type, out uint dpiX, out uint dpiY);

    [DllImport("user32.dll", SetLastError = true)]
    internal static extern bool GetWindowRect(nint hwnd, out RECT rect);

    [DllImport("user32.dll")]
    internal static extern nint GetDC(nint hwnd);

    [DllImport("user32.dll")]
    internal static extern int ReleaseDC(nint hwnd, nint hdc);

    [DllImport("gdi32.dll")]
    private static extern uint GetPixel(nint hdc, int x, int y);

    [DllImport("user32.dll")]
    public static extern short GetAsyncKeyState(int key);

    /// <summary>Whether the key is held down right now, whichever window has the focus.</summary>
    public static bool IsKeyDown(uint key) => (GetAsyncKeyState((int)key) & KeyDownBit) != 0;

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(nint hwnd, int attribute, ref int value, int size);

    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(nint hwnd);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern int SetWindowRgn(nint hwnd, nint region, bool redraw);

    [DllImport("gdi32.dll")]
    private static extern nint CreateRoundRectRgn(int left, int top, int right, int bottom, int ellipseWidth, int ellipseHeight);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool Shell_NotifyIcon(uint message, ref NOTIFYICONDATA data);

    [DllImport("user32.dll")]
    private static extern uint GetClipboardSequenceNumber();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool OpenClipboard(nint hwnd);

    [DllImport("user32.dll")]
    private static extern bool CloseClipboard();

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool EmptyClipboard();

    [DllImport("user32.dll")]
    private static extern nint GetClipboardData(uint format);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern nint SetClipboardData(uint format, nint memory);

    [DllImport("user32.dll")]
    private static extern bool IsClipboardFormatAvailable(uint format);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern uint RegisterClipboardFormat(string name);

    [DllImport("kernel32.dll")]
    private static extern nint GlobalAlloc(uint flags, nuint bytes);

    [DllImport("kernel32.dll")]
    private static extern nint GlobalLock(nint memory);

    [DllImport("kernel32.dll")]
    private static extern bool GlobalUnlock(nint memory);

    [DllImport("kernel32.dll")]
    private static extern nint GlobalFree(nint memory);

    [DllImport("kernel32.dll")]
    private static extern nuint GlobalSize(nint memory);

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern nint SHGetFileInfo(string path, uint attributes, ref SHFILEINFO info, uint size, uint flags);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool DestroyIcon(nint icon);

    public static void DestroyIconHandle(nint icon)
    {
        if (icon != 0 && !DestroyIcon(icon))
        {
            Log.Write("Icon", new InvalidOperationException("An icon could not be released (" + Marshal.GetLastWin32Error() + ")."));
        }
    }

    [DllImport("user32.dll")]
    private static extern bool DrawIconEx(nint hdc, int x, int y, nint icon, int width, int height, uint step, nint brush, uint flags);

    [DllImport("gdi32.dll", SetLastError = true)]
    internal static extern nint CreateCompatibleDC(nint hdc);

    [DllImport("gdi32.dll", SetLastError = true)]
    internal static extern nint CreateCompatibleBitmap(nint dc, int width, int height);

    [DllImport("gdi32.dll")]
    internal static extern bool DeleteDC(nint hdc);

    [DllImport("gdi32.dll")]
    internal static extern nint SelectObject(nint hdc, nint obj);

    [DllImport("gdi32.dll")]
    internal static extern bool DeleteObject(nint obj);

    [DllImport("gdi32.dll", SetLastError = true)]
    internal static extern bool BitBlt(nint dest, int x, int y, int width, int height, nint src, int srcX, int srcY, uint rop);

    [DllImport("gdi32.dll", SetLastError = true)]
    internal static extern int GetDIBits(nint dc, nint bitmap, uint start, uint lines, byte[] bits, ref BITMAPINFO info, uint usage);

    [DllImport("gdi32.dll", SetLastError = true)]
    private static extern nint CreateDIBSection(nint hdc, ref BITMAPINFO info, uint usage, out nint bits, nint section, uint offset);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern nint CreateIconIndirect(ref ICONINFO info);

    [DllImport("gdi32.dll")]
    private static extern nint CreateBitmap(int width, int height, uint planes, uint bits, nint data);

    [DllImport("kernel32.dll")]
    public static extern uint SetThreadExecutionState(uint flags);

    public static int DipToPx(double dip, uint dpi) => (int)Math.Round(dip * dpi / 96.0);

    public static void Style(nint hwnd, bool hideFromTaskbar, bool noActivate)
    {
        var style = (int)GetWindowLongPtr(hwnd, GwlExStyle);
        if (hideFromTaskbar)
        {
            style |= WsExToolWindow;
            style &= ~WsExAppWindow;
        }

        if (noActivate)
        {
            style |= WsExNoActivate;
        }

        SetWindowLongPtr(hwnd, GwlExStyle, style);
    }

    public static void Round(nint hwnd)
    {
        if (Environment.OSVersion.Version.Build < Metrics.Windows11Build)
        {
            return;
        }

        var preference = DwmCornerRound;
        var result = DwmSetWindowAttribute(hwnd, DwmCornerPreference, ref preference, sizeof(int));
        if (result != 0)
        {
            Log.Write("Window", new InvalidOperationException("Rounded corners were not applied (" + result + ")."));
        }
    }

    public static void ClipRounded(nint hwnd, double radiusDip)
    {
        if (!GetWindowRect(hwnd, out var rect))
        {
            return;
        }

        var diameter = DipToPx(radiusDip * 2, GetDpiForWindow(hwnd));
        var region = CreateRoundRectRgn(0, 0, rect.Right - rect.Left + 1, rect.Bottom - rect.Top + 1, diameter, diameter);
        if (region == 0)
        {
            Log.Write("Window", new InvalidOperationException("The rounded shape could not be made."));
            return;
        }

        if (SetWindowRgn(hwnd, region, true) == 0)
        {
            DeleteObject(region);
            Log.Write("Window", new InvalidOperationException("The rounded shape was not applied (" + Marshal.GetLastWin32Error() + ")."));
        }
    }

    public static string ForegroundExecutable() => ExecutableOf(GetForegroundWindow());

    /// <summary>The path of the program that owns a window, or empty when it cannot be named.</summary>
    public static string ExecutableOf(nint hwnd)
    {
        if (hwnd == 0)
        {
            return "";
        }

        GetWindowThreadProcessId(hwnd, out var pid);
        if (pid == 0 || pid == (uint)Environment.ProcessId)
        {
            return "";
        }

        var process = OpenProcess(ProcessQueryLimited, false, pid);
        if (process == 0)
        {
            if (!_loggedProcess)
            {
                _loggedProcess = true;
                Log.Write("Foreground", new InvalidOperationException("A foreground program could not be named (" + Marshal.GetLastWin32Error() + ")."));
            }

            return "";
        }

        try
        {
            var buffer = new char[1024];
            var size = (uint)buffer.Length;
            if (!QueryFullProcessImageName(process, 0, buffer, ref size))
            {
                throw new InvalidOperationException("The foreground program name could not be read (" + Marshal.GetLastWin32Error() + ").");
            }

            return new string(buffer, 0, (int)size);
        }
        finally
        {
            CloseHandle(process);
        }
    }

    public readonly record struct WorkArea(int Left, int Top, int Right, int Bottom, uint Dpi);

    public static WorkArea WorkAreaAt(int x, int y)
    {
        var point = new POINT { X = x, Y = y };
        var monitor = MonitorFromPoint(point, MonitorDefaultToNearest);
        var info = new MONITORINFO { cbSize = Marshal.SizeOf<MONITORINFO>() };
        if (monitor == 0 || !GetMonitorInfo(monitor, ref info))
        {
            throw new InvalidOperationException("The monitor layout could not be read.");
        }

        uint dpi = 96;
        if (GetDpiForMonitor(monitor, 0, out var dpiX, out _) == 0 && dpiX > 0)
        {
            dpi = dpiX;
        }

        return new WorkArea(info.rcWork.Left, info.rcWork.Top, info.rcWork.Right, info.rcWork.Bottom, dpi);
    }

    public static bool PasteKeystroke(nint target) => ControlKeystroke(target, VkV);

    /// <summary>Copies what is selected in the window, by pressing Ctrl+C there.</summary>
    public static bool CopyKeystroke(nint target) => ControlKeystroke(target, VkC);

    private static bool ControlKeystroke(nint target, int key)
    {
        if (target == 0 || !IsWindow(target))
        {
            return false;
        }

        var current = GetCurrentThreadId();
        var targetThread = GetWindowThreadProcessId(target, out _);
        var attached = targetThread != 0 && targetThread != current && AttachThreadInput(current, targetThread, true);
        try
        {
            SetForegroundWindow(target);
            if (!IsWindow(target) || GetForegroundWindow() != target)
            {
                return false;
            }

            var inputs = new[]
            {
                Key(VkControl, false),
                Key(key, false),
                Key(key, true),
                Key(VkControl, true),
            };
            var sent = SendInput((uint)inputs.Length, inputs, Marshal.SizeOf<INPUT>());
            if (sent != inputs.Length)
            {
                throw new InvalidOperationException("The keystroke did not land (" + Marshal.GetLastWin32Error() + ").");
            }

            return true;
        }
        finally
        {
            if (attached)
            {
                AttachThreadInput(current, targetThread, false);
            }
        }
    }

    /// <summary>Types text into the window that has the focus, a character at a time, without touching the clipboard.</summary>
    public static void TypeText(string text)
    {
        var inputs = new List<INPUT>(text.Length * 2);
        foreach (var character in text)
        {
            if (character == '\r')
            {
                continue;
            }

            if (character == '\n')
            {
                inputs.Add(Key(VkReturn, false));
                inputs.Add(Key(VkReturn, true));
                continue;
            }

            inputs.Add(Character(character, false));
            inputs.Add(Character(character, true));
        }

        for (var offset = 0; offset < inputs.Count; offset += TypeBatch)
        {
            var batch = inputs.GetRange(offset, Math.Min(TypeBatch, inputs.Count - offset)).ToArray();
            if (SendInput((uint)batch.Length, batch, Marshal.SizeOf<INPUT>()) != batch.Length)
            {
                throw new InvalidOperationException("The text did not land (" + Marshal.GetLastWin32Error() + ").");
            }
        }
    }

    private static INPUT Character(char character, bool up) => new()
    {
        type = InputKeyboard,
        U = new InputUnion
        {
            ki = new KEYBDINPUT
            {
                wScan = character,
                dwFlags = KeyEventUnicode | (up ? KeyEventKeyUp : 0),
            },
        },
    };

    /// <summary>Lets go of Shift, Alt and Windows if they are held, so a shortcut that used them does not change the keystroke sent next.</summary>
    public static void ReleaseModifiers()
    {
        var released = new List<INPUT>();
        foreach (var key in new[] { VkShift, VkMenu, VkLeftWin, VkRightWin })
        {
            if ((GetAsyncKeyState(key) & KeyDownBit) != 0)
            {
                released.Add(Key(key, true));
            }
        }

        if (released.Count > 0 && SendInput((uint)released.Count, released.ToArray(), Marshal.SizeOf<INPUT>()) != released.Count)
        {
            throw new InvalidOperationException("The held keys could not be released (" + Marshal.GetLastWin32Error() + ").");
        }
    }

    public static uint ClipboardSequence() => GetClipboardSequenceNumber();

    /// <summary>Empties the clipboard.</summary>
    public static void ClearClipboard(nint owner) => WriteClipboard(owner, []);

    public static bool ClipboardExcluded(nint owner)
    {
        if (!OpenClipboard(owner))
        {
            throw new InvalidOperationException("The clipboard was busy (" + Marshal.GetLastWin32Error() + ").");
        }

        try
        {
            if (FormatPresent(ExcludeMonitorFormat) || FormatPresent(ViewerIgnoreFormat))
            {
                return true;
            }

            return DwordExcludes(HistoryFormat) || DwordExcludes(CloudFormat);
        }
        finally
        {
            CloseClipboard();
        }
    }

    private static bool FormatPresent(string name)
    {
        var format = RegisterClipboardFormat(name);
        return format != 0 && IsClipboardFormatAvailable(format);
    }

    private static bool DwordExcludes(string name)
    {
        var format = RegisterClipboardFormat(name);
        if (format == 0 || !IsClipboardFormatAvailable(format))
        {
            return false;
        }

        var handle = GetClipboardData(format);
        if (handle == 0)
        {
            return false;
        }

        var size = GlobalSize(handle);
        if (size == 0)
        {
            return false;
        }

        var count = size >= (nuint)ClipboardFlagBytes ? ClipboardFlagBytes : (int)size;
        var pointer = GlobalLock(handle);
        if (pointer == 0)
        {
            return false;
        }

        try
        {
            var bytes = new byte[count];
            Marshal.Copy(pointer, bytes, 0, count);
            foreach (var value in bytes)
            {
                if (value != 0)
                {
                    return false;
                }
            }

            return true;
        }
        finally
        {
            GlobalUnlock(handle);
        }
    }

    public static void SetClipboardText(nint owner, string text, bool excludeFromHistory)
    {
        var items = new List<(uint Format, nint Memory)>();
        try
        {
            items.Add((CfUnicodeText, AllocUnicode(text)));
            if (excludeFromHistory)
            {
                AddExcluded(items);
            }

            WriteClipboard(owner, items);
        }
        catch
        {
            FreeAll(items);
            throw;
        }
    }

    public static void SetClipboardFiles(nint owner, IReadOnlyList<string> paths)
    {
        var items = new List<(uint Format, nint Memory)>();
        try
        {
            items.Add((CfHdrop, AllocDrop(paths)));
            WriteClipboard(owner, items);
        }
        catch
        {
            FreeAll(items);
            throw;
        }
    }

    public static void SetClipboardImage(nint owner, int width, int height, byte[] topDownBgra, byte[] pngBytes)
    {
        var items = new List<(uint Format, nint Memory)>();
        try
        {
            items.Add((CfDib, AllocDib(width, height, topDownBgra)));
            var pngFormat = RegisterClipboardFormat("PNG");
            if (pngFormat != 0)
            {
                items.Add((pngFormat, AllocBytes(pngBytes, "The PNG image could not be stored on the clipboard.")));
            }

            WriteClipboard(owner, items);
        }
        catch
        {
            FreeAll(items);
            throw;
        }
    }

    public static (byte B, byte G, byte R) PixelUnderCursor()
    {
        GetCursorPos(out var point);
        var dc = GetDC(0);
        if (dc == 0)
        {
            throw new InvalidOperationException("The screen colour could not be read.");
        }

        try
        {
            var color = GetPixel(dc, point.X, point.Y);
            return ((byte)((color >> 16) & 0xFF), (byte)((color >> 8) & 0xFF), (byte)(color & 0xFF));
        }
        finally
        {
            ReleaseDC(0, dc);
        }
    }

    public static nint BrandIcon(int shiftY, bool paused, bool lightMark, bool recording)
    {
        const int size = IconSize;
        var info = new BITMAPINFO
        {
            Header = new BITMAPINFOHEADER
            {
                biSize = Marshal.SizeOf<BITMAPINFOHEADER>(),
                biWidth = size,
                biHeight = -size,
                biPlanes = 1,
                biBitCount = 32,
            },
        };
        var screen = GetDC(0);
        var dib = CreateDIBSection(screen, ref info, 0, out var bits, 0, 0);
        var drawError = Marshal.GetLastWin32Error();
        ReleaseDC(0, screen);
        if (dib == 0 || bits == 0)
        {
            throw new InvalidOperationException("The tray picture could not be drawn (" + drawError + ").");
        }

        var pixels = new byte[size * size * 4];
        DrawBrand(pixels, size, shiftY, paused, lightMark, recording);
        Marshal.Copy(pixels, 0, bits, pixels.Length);
        var mask = CreateBitmap(size, size, 1, 1, 0);
        var iconInfo = new ICONINFO { fIcon = true, hbmColor = dib, hbmMask = mask };
        var icon = CreateIconIndirect(ref iconInfo);
        var iconError = Marshal.GetLastWin32Error();
        DeleteObject(dib);
        DeleteObject(mask);
        if (icon == 0)
        {
            throw new InvalidOperationException("The tray picture could not be made (" + iconError + ").");
        }

        return icon;
    }

    public static Microsoft.UI.Xaml.Media.ImageSource? ShellIcon(string path, bool directory)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return null;
        }

        if (_icons.TryGetValue(path, out var cached))
        {
            _iconOrder.Remove(cached.Node);
            _iconOrder.AddFirst(cached.Node);
            return cached.Source;
        }

        var info = new SHFILEINFO();
        var flags = ShgfiIcon | ShgfiSmallIcon;
        if (!File.Exists(path) && !Directory.Exists(path))
        {
            flags |= ShgfiUseFileAttributes;
        }

        var attributes = directory ? FileAttributeDirectory : FileAttributeNormal;
        var found = SHGetFileInfo(path, attributes, ref info, (uint)Marshal.SizeOf<SHFILEINFO>(), flags);
        if (found == 0 || info.hIcon == 0)
        {
            if (!_loggedIcon)
            {
                _loggedIcon = true;
                Log.Write("Icon", new InvalidOperationException("A file icon could not be read for " + path + "."));
            }

            return null;
        }

        try
        {
            var source = IconBitmap(info.hIcon, (int)Metrics.IconSize);
            if (source is not null)
            {
                RememberIcon(path, source);
            }

            return source;
        }
        finally
        {
            DestroyIcon(info.hIcon);
        }
    }

    private sealed class CachedIcon
    {
        public required Microsoft.UI.Xaml.Media.ImageSource Source { get; init; }
        public required LinkedListNode<string> Node { get; init; }
    }

    private static readonly Dictionary<string, CachedIcon> _icons = new(StringComparer.OrdinalIgnoreCase);
    private static readonly LinkedList<string> _iconOrder = new();

    private static void RememberIcon(string path, Microsoft.UI.Xaml.Media.ImageSource source)
    {
        var node = _iconOrder.AddFirst(path);
        _icons[path] = new CachedIcon { Source = source, Node = node };
        while (_icons.Count > Metrics.IconCacheLimit && _iconOrder.Last is LinkedListNode<string> last)
        {
            _iconOrder.RemoveLast();
            _icons.Remove(last.Value);
        }
    }

    private static Microsoft.UI.Xaml.Media.Imaging.WriteableBitmap? IconBitmap(nint icon, int size)
    {
        var info = new BITMAPINFO
        {
            Header = new BITMAPINFOHEADER
            {
                biSize = Marshal.SizeOf<BITMAPINFOHEADER>(),
                biWidth = size,
                biHeight = -size,
                biPlanes = 1,
                biBitCount = 32,
            },
        };
        var screen = GetDC(0);
        var dc = CreateCompatibleDC(screen);
        var dib = CreateDIBSection(screen, ref info, 0, out var bits, 0, 0);
        ReleaseDC(0, screen);
        if (dc == 0 || dib == 0 || bits == 0)
        {
            if (dc != 0)
            {
                DeleteDC(dc);
            }

            if (dib != 0)
            {
                DeleteObject(dib);
            }

            return null;
        }

        var previous = SelectObject(dc, dib);
        DrawIconEx(dc, 0, 0, icon, size, size, 0, 0, 3);
        SelectObject(dc, previous);
        DeleteDC(dc);
        var pixels = new byte[size * size * 4];
        Marshal.Copy(bits, pixels, 0, pixels.Length);
        DeleteObject(dib);
        var bitmap = new Microsoft.UI.Xaml.Media.Imaging.WriteableBitmap(size, size);
        using (var stream = System.Runtime.InteropServices.WindowsRuntime.WindowsRuntimeBufferExtensions.AsStream(bitmap.PixelBuffer))
        {
            stream.Write(pixels, 0, pixels.Length);
        }

        bitmap.Invalidate();
        return bitmap;
    }

    private const int RecordingDotDivisor = 4;
    private const byte RecordingRed = 0xE5;
    private const byte RecordingGreen = 0x48;
    private const byte RecordingBlue = 0x4D;

    private static void DrawBrand(byte[] pixels, int size, int shiftY, bool paused, bool lightMark, bool recording)
    {
        var alpha = Mark.Alpha(size);
        var level = (byte)(lightMark ? ChannelMax : 0);
        for (var y = 0; y < size; y++)
        {
            var sourceY = y - shiftY;
            if (sourceY < 0 || sourceY >= size)
            {
                continue;
            }

            for (var x = 0; x < size; x++)
            {
                var opacity = alpha[sourceY * size + x];
                if (paused)
                {
                    opacity = (byte)(opacity * PausedMarkPercent / PercentMax);
                }

                var channel = (byte)(level * opacity / ChannelMax);
                Set(pixels, size, x, y, channel, channel, channel, opacity);
            }
        }

        if (recording)
        {
            DrawRecordingDot(pixels, size);
        }
    }

    private static void DrawRecordingDot(byte[] pixels, int size)
    {
        var radius = size / RecordingDotDivisor;
        var centre = size - radius - 1;
        for (var y = centre - radius; y <= centre + radius; y++)
        {
            for (var x = centre - radius; x <= centre + radius; x++)
            {
                if ((x - centre) * (x - centre) + (y - centre) * (y - centre) <= radius * radius)
                {
                    Set(pixels, size, x, y, RecordingRed, RecordingGreen, RecordingBlue, ChannelMax);
                }
            }
        }
    }

    private static void Set(byte[] pixels, int size, int x, int y, byte r, byte g, byte b, byte a)
    {
        if (x < 0 || y < 0 || x >= size || y >= size)
        {
            return;
        }

        var offset = (y * size + x) * 4;
        pixels[offset] = b;
        pixels[offset + 1] = g;
        pixels[offset + 2] = r;
        pixels[offset + 3] = a;
    }

    private static void WriteClipboard(nint owner, List<(uint Format, nint Memory)> items)
    {
        if (owner == 0)
        {
            throw new InvalidOperationException("Yank does not have a clipboard owner window.");
        }

        if (!OpenClipboard(owner))
        {
            throw new InvalidOperationException("The clipboard was busy (" + Marshal.GetLastWin32Error() + ").");
        }

        try
        {
            if (!EmptyClipboard())
            {
                throw new InvalidOperationException("The clipboard could not be cleared (" + Marshal.GetLastWin32Error() + ").");
            }

            for (var index = 0; index < items.Count; index++)
            {
                var (format, memory) = items[index];
                if (SetClipboardData(format, memory) == 0)
                {
                    throw new InvalidOperationException("The clipboard rejected format " + format + " (" + Marshal.GetLastWin32Error() + ").");
                }

                items[index] = (format, 0);
            }
        }
        finally
        {
            CloseClipboard();
        }
    }

    private static void FreeAll(List<(uint Format, nint Memory)> items)
    {
        for (var index = 0; index < items.Count; index++)
        {
            if (items[index].Memory != 0)
            {
                GlobalFree(items[index].Memory);
                items[index] = (items[index].Format, 0);
            }
        }
    }

    private static nint AllocUnicode(string text)
    {
        var chars = text.ToCharArray();
        var bytes = (chars.Length + 1) * 2;
        var memory = GlobalAlloc(GmemMoveable, (nuint)bytes);
        var pointer = memory == 0 ? 0 : GlobalLock(memory);
        if (pointer == 0)
        {
            if (memory != 0)
            {
                GlobalFree(memory);
            }

            throw new InvalidOperationException("The clipboard text could not be stored.");
        }

        Marshal.Copy(chars, 0, pointer, chars.Length);
        Marshal.WriteInt16(pointer, chars.Length * 2, 0);
        GlobalUnlock(memory);
        return memory;
    }

    private static void AddExcluded(List<(uint Format, nint Memory)> items)
    {
        var zero = new byte[ClipboardFlagBytes];
        AddNamedFormat(items, ExcludeMonitorFormat, zero);
        AddNamedFormat(items, HistoryFormat, zero);
        AddNamedFormat(items, CloudFormat, zero);
    }

    private static void AddNamedFormat(List<(uint Format, nint Memory)> items, string format, byte[] data)
    {
        var id = RegisterClipboardFormat(format);
        if (id == 0)
        {
            throw new InvalidOperationException("The clipboard format " + format + " could not be registered.");
        }

        items.Add((id, AllocBytes(data, "The clipboard format " + format + " could not be stored.")));
    }

    private static nint AllocBytes(byte[] data, string errorMessage)
    {
        var memory = GlobalAlloc(GmemMoveable, (nuint)data.Length);
        var pointer = memory == 0 ? 0 : GlobalLock(memory);
        if (pointer == 0)
        {
            if (memory != 0)
            {
                GlobalFree(memory);
            }

            throw new InvalidOperationException(errorMessage);
        }

        Marshal.Copy(data, 0, pointer, data.Length);
        GlobalUnlock(memory);
        return memory;
    }

    private static nint AllocDrop(IReadOnlyList<string> paths)
    {
        var builder = new StringBuilder();
        foreach (var path in paths)
        {
            if (path.Length > 0)
            {
                builder.Append(path);
                builder.Append('\0');
            }
        }

        builder.Append('\0');
        var chars = builder.ToString().ToCharArray();
        var header = 20;
        var bytes = header + chars.Length * 2;
        var memory = GlobalAlloc(GmemMoveableZeroed, (nuint)bytes);
        var pointer = memory == 0 ? 0 : GlobalLock(memory);
        if (pointer == 0)
        {
            if (memory != 0)
            {
                GlobalFree(memory);
            }

            throw new InvalidOperationException("The file list could not be stored on the clipboard.");
        }

        Marshal.WriteInt32(pointer, 0, header);
        Marshal.WriteInt32(pointer, 16, 1);
        Marshal.Copy(chars, 0, pointer + header, chars.Length);
        GlobalUnlock(memory);
        return memory;
    }

    private static nint AllocDib(int width, int height, byte[] topDownBgra)
    {
        var header = Marshal.SizeOf<BITMAPINFOHEADER>();
        var stride = width * 4;
        var memory = GlobalAlloc(GmemMoveableZeroed, (nuint)(header + stride * height));
        var pointer = memory == 0 ? 0 : GlobalLock(memory);
        if (pointer == 0)
        {
            if (memory != 0)
            {
                GlobalFree(memory);
            }

            throw new InvalidOperationException("The image could not be stored on the clipboard.");
        }

        Marshal.WriteInt32(pointer, 0, header);
        Marshal.WriteInt32(pointer, 4, width);
        Marshal.WriteInt32(pointer, 8, height);
        Marshal.WriteInt16(pointer, 12, 1);
        Marshal.WriteInt16(pointer, 14, 32);
        for (var y = 0; y < height; y++)
        {
            Marshal.Copy(topDownBgra, (height - 1 - y) * stride, pointer + header + y * stride, stride);
        }

        GlobalUnlock(memory);
        return memory;
    }

    private static INPUT Key(int virtualKey, bool up) => new()
    {
        type = InputKeyboard,
        U = new InputUnion
        {
            ki = new KEYBDINPUT
            {
                wVk = (ushort)virtualKey,
                dwFlags = up ? KeyEventKeyUp : 0,
            },
        },
    };

    [StructLayout(LayoutKind.Sequential)]
    private struct INPUT
    {
        public uint type;
        public InputUnion U;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct InputUnion
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public nint dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public nint dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct MONITORINFO
    {
        public int cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct NOTIFYICONDATA
    {
        public int cbSize;
        public nint hWnd;
        public uint uID;
        public uint uFlags;
        public uint uCallbackMessage;
        public nint hIcon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string szTip;
        public uint dwState;
        public uint dwStateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string szInfo;
        public uint uTimeoutOrVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
        public string szInfoTitle;
        public uint dwInfoFlags;
        public Guid guidItem;
        public nint hBalloonIcon;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct BITMAPINFOHEADER
    {
        public int biSize;
        public int biWidth;
        public int biHeight;
        public short biPlanes;
        public short biBitCount;
        public int biCompression;
        public int biSizeImage;
        public int biXPelsPerMeter;
        public int biYPelsPerMeter;
        public int biClrUsed;
        public int biClrImportant;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct BITMAPINFO
    {
        public BITMAPINFOHEADER Header;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ICONINFO
    {
        [MarshalAs(UnmanagedType.Bool)] public bool fIcon;
        public int xHotspot;
        public int yHotspot;
        public nint hbmMask;
        public nint hbmColor;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct SHFILEINFO
    {
        public nint hIcon;
        public int iIcon;
        public uint dwAttributes;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szDisplayName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 80)]
        public string szTypeName;
    }

    [DllImport("wtsapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool WTSRegisterSessionNotification(nint hWnd, uint dwFlags);

    [DllImport("wtsapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool WTSUnRegisterSessionNotification(nint hWnd);
}

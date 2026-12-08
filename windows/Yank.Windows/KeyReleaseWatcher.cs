// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;

namespace Yank.Windows;

/// <summary>
/// Tells when a key goes up, through a low-level keyboard hook that only watches. It is installed while a key is held and removed
/// when the key goes up, and it never swallows a keystroke.
/// </summary>
internal sealed class KeyReleaseWatcher : IDisposable
{
    private const int WhKeyboardLl = 13;
    private const int WmKeyUp = 0x0101;
    private const int WmSysKeyUp = 0x0105;

    private readonly HookProc _procedure;
    private readonly uint _key;
    private readonly Action _released;
    private nint _hook;

    public KeyReleaseWatcher(uint key, Action released)
    {
        _key = key;
        _released = released;
        _procedure = OnKey;
        _hook = SetWindowsHookEx(WhKeyboardLl, _procedure, GetModuleHandle(null), 0);
        if (_hook == 0)
        {
            throw new InvalidOperationException("Yank could not watch the keyboard (" + Marshal.GetLastWin32Error() + ").");
        }
    }

    private delegate nint HookProc(int code, nint wParam, nint lParam);

    public void Dispose()
    {
        if (_hook != 0)
        {
            _ = UnhookWindowsHookEx(_hook);
            _hook = 0;
        }
    }

    private nint OnKey(int code, nint wParam, nint lParam)
    {
        if (code >= 0 && (wParam == WmKeyUp || wParam == WmSysKeyUp) && (uint)Marshal.ReadInt32(lParam) == _key)
        {
            _released();
        }

        return CallNextHookEx(_hook, code, wParam, lParam);
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern nint SetWindowsHookEx(int hookId, HookProc procedure, nint module, uint threadId);

    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool UnhookWindowsHookEx(nint hook);

    [DllImport("user32.dll")]
    private static extern nint CallNextHookEx(nint hook, int code, nint wParam, nint lParam);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern nint GetModuleHandle(string? name);
}

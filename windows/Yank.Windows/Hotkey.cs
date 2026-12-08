// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using Windows.System;

namespace Yank.Windows;

internal sealed class HotkeyGesture
{
    private const uint VkBack = 0x08;
    private const uint VkTab = 0x09;
    private const uint VkPageUp = 0x21;
    private const uint VkPageDown = 0x22;
    private const uint VkEnd = 0x23;
    private const uint VkHome = 0x24;
    private const uint VkLeft = 0x25;
    private const uint VkUp = 0x26;
    private const uint VkRight = 0x27;
    private const uint VkDown = 0x28;
    private const uint VkInsert = 0x2D;
    private const uint VkDelete = 0x2E;
    private const uint VkNum0 = 0x60;
    private const uint VkNum9 = 0x69;
    private const uint VkF1 = 0x70;
    private const uint VkF24 = 0x87;
    private const uint VkOem1 = 0xBA;
    private const uint VkOemPlus = 0xBB;
    private const uint VkOemMinus = 0xBD;
    private const uint VkOemPeriod = 0xBE;
    private const uint VkOem2 = 0xBF;
    private const uint VkOem3 = 0xC0;
    private const uint VkOem4 = 0xDB;
    private const uint VkOem5 = 0xDC;
    private const uint VkOem6 = 0xDD;
    private const uint VkOem7 = 0xDE;
    private const uint MaxVirtualKey = 0xFF;

    public HotkeyGesture(uint modifiers, uint key, string text)
    {
        Modifiers = modifiers;
        Key = key;
        Text = text;
    }

    public uint Modifiers { get; }
    public uint Key { get; }
    public string Text { get; }

    public static HotkeyGesture PanelDefault { get; } = Parse("Win+Shift+V");
    public static HotkeyGesture SettingsDefault { get; } = Parse("Ctrl+,");
    public static HotkeyGesture PastePlainDefault { get; } = Parse("Ctrl+Alt+Shift+V");
    public static HotkeyGesture SaveDefault { get; } = Parse("Ctrl+Alt+S");
    public static HotkeyGesture AlternatePanel { get; } = Parse("Ctrl+Alt+Space");

    public static HotkeyGesture Parse(string text)
    {
        uint modifiers = 0;
        uint key = 0;
        var parts = text.Split('+', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        if (parts.Length == 0)
        {
            throw new FormatException("A shortcut needs a key.");
        }

        for (var index = 0; index < parts.Length; index++)
        {
            var part = parts[index];
            var isLast = index == parts.Length - 1;
            if (!isLast || part.Equals("Ctrl", StringComparison.OrdinalIgnoreCase) || part.Equals("Alt", StringComparison.OrdinalIgnoreCase) || part.Equals("Shift", StringComparison.OrdinalIgnoreCase) || part.Equals("Win", StringComparison.OrdinalIgnoreCase))
            {
                modifiers |= part.ToLowerInvariant() switch
                {
                    "ctrl" or "control" => Native.ModControl,
                    "alt" => Native.ModAlt,
                    "shift" => Native.ModShift,
                    "win" => Native.ModWin,
                    _ => throw new FormatException("Yank does not know the key " + part + "."),
                };
                if (!isLast)
                {
                    continue;
                }
            }

            key = KeyCode(part);
        }

        if (key == 0)
        {
            throw new FormatException("A shortcut needs a key.");
        }

        return new HotkeyGesture(modifiers, key, Format(modifiers, key));
    }

    public static HotkeyGesture? FromKey(VirtualKey key, bool control, bool alt, bool shift, bool win)
    {
        if (key is VirtualKey.Control or VirtualKey.Shift or VirtualKey.Menu or VirtualKey.LeftWindows or VirtualKey.RightWindows)
        {
            return null;
        }

        uint modifiers = 0;
        if (control)
        {
            modifiers |= Native.ModControl;
        }

        if (alt)
        {
            modifiers |= Native.ModAlt;
        }

        if (shift)
        {
            modifiers |= Native.ModShift;
        }

        if (win)
        {
            modifiers |= Native.ModWin;
        }

        var code = key switch
        {
            VirtualKey.Space => (uint)Native.VkSpace,
            VirtualKey.Enter => (uint)Native.VkReturn,
            _ => (uint)key,
        };
        if (code == 0 || code > MaxVirtualKey)
        {
            return null;
        }

        return new HotkeyGesture(modifiers, code, Format(modifiers, code));
    }

    public static string Format(uint modifiers, uint key)
    {
        var parts = new List<string>();
        if ((modifiers & Native.ModWin) != 0)
        {
            parts.Add("Win");
        }

        if ((modifiers & Native.ModControl) != 0)
        {
            parts.Add("Ctrl");
        }

        if ((modifiers & Native.ModAlt) != 0)
        {
            parts.Add("Alt");
        }

        if ((modifiers & Native.ModShift) != 0)
        {
            parts.Add("Shift");
        }

        parts.Add(KeyName(key));
        return string.Join('+', parts);
    }

    private static uint KeyCode(string part)
    {
        var lower = part.ToLowerInvariant();
        switch (lower)
        {
            case "space": return Native.VkSpace;
            case "enter" or "return": return Native.VkReturn;
            case "tab": return VkTab;
            case "backspace" or "back": return VkBack;
            case "delete" or "del": return VkDelete;
            case "insert" or "ins": return VkInsert;
            case "home": return VkHome;
            case "end": return VkEnd;
            case "pageup" or "pgup": return VkPageUp;
            case "pagedown" or "pgdn": return VkPageDown;
            case "up": return VkUp;
            case "down": return VkDown;
            case "left": return VkLeft;
            case "right": return VkRight;
            case "," or "comma": return Native.VkOemComma;
            case "." or "period": return VkOemPeriod;
            case "/" or "slash": return VkOem2;
            case ";" or "semicolon": return VkOem1;
            case "'" or "quote": return VkOem7;
            case "[" or "leftbracket": return VkOem4;
            case "]" or "rightbracket": return VkOem6;
            case "\\" or "backslash": return VkOem5;
            case "-" or "minus": return VkOemMinus;
            case "=" or "equals": return VkOemPlus;
            case "`" or "grave": return VkOem3;
        }

        if (lower.Length is 2 or 3 && lower[0] == 'f' && uint.TryParse(lower[1..], NumberStyles.None, CultureInfo.InvariantCulture, out var fNumber) && fNumber is >= 1 and <= 24)
        {
            return VkF1 + fNumber - 1;
        }

        if (lower.Length == 4 && lower.StartsWith("num", StringComparison.Ordinal) && uint.TryParse(lower[3..], NumberStyles.None, CultureInfo.InvariantCulture, out var numDigit) && numDigit <= 9)
        {
            return VkNum0 + numDigit;
        }

        if (lower.StartsWith("key", StringComparison.Ordinal) && uint.TryParse(lower[3..], NumberStyles.None, CultureInfo.InvariantCulture, out var rawCode) && rawCode is >= 1 and <= MaxVirtualKey)
        {
            return rawCode;
        }

        if (part.Length == 1 && char.IsLetterOrDigit(part[0]))
        {
            return char.ToUpperInvariant(part[0]);
        }

        throw new FormatException("Yank does not know the key " + part + ".");
    }

    private static string KeyName(uint key) => key switch
    {
        Native.VkSpace => "Space",
        Native.VkReturn => "Enter",
        VkTab => "Tab",
        VkBack => "Backspace",
        VkDelete => "Delete",
        VkInsert => "Insert",
        VkHome => "Home",
        VkEnd => "End",
        VkPageUp => "PageUp",
        VkPageDown => "PageDown",
        VkUp => "Up",
        VkDown => "Down",
        VkLeft => "Left",
        VkRight => "Right",
        Native.VkOemComma => ",",
        VkOemPeriod => ".",
        VkOem2 => "/",
        VkOem1 => ";",
        VkOem7 => "'",
        VkOem4 => "[",
        VkOem6 => "]",
        VkOem5 => "\\",
        VkOemMinus => "-",
        VkOemPlus => "=",
        VkOem3 => "`",
        >= VkF1 and <= VkF24 => "F" + (key - VkF1 + 1).ToString(CultureInfo.InvariantCulture),
        >= VkNum0 and <= VkNum9 => "Num" + (key - VkNum0).ToString(CultureInfo.InvariantCulture),
        >= 'A' and <= 'Z' => ((char)key).ToString(),
        >= '0' and <= '9' => ((char)key).ToString(),
        _ => "Key" + key.ToString(CultureInfo.InvariantCulture),
    };
}

internal static class KeyState
{
    public static bool Control() => Down(VirtualKey.Control);
    public static bool Shift() => Down(VirtualKey.Shift);
    public static bool Alt() => Down(VirtualKey.Menu);
    public static bool Win() => Down(VirtualKey.LeftWindows) || Down(VirtualKey.RightWindows);

    private static bool Down(VirtualKey key) => Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
}

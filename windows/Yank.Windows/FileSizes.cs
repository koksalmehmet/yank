// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using System.Text;

namespace Yank.Windows;

/// <summary>Writes a size the way File Explorer does, such as "2.4 MB", through the shell's own formatter.</summary>
internal static class FileSizes
{
    private const int BufferCharacters = 32;

    [DllImport("shlwapi.dll", CharSet = CharSet.Unicode)]
    private static extern nint StrFormatByteSizeW(long size, StringBuilder buffer, uint capacity);

    public static string Format(long bytes)
    {
        var buffer = new StringBuilder(BufferCharacters);
        return StrFormatByteSizeW(Math.Max(bytes, 0), buffer, BufferCharacters) == 0
            ? bytes.ToString(System.Globalization.CultureInfo.CurrentCulture) + " bytes"
            : buffer.ToString();
    }
}

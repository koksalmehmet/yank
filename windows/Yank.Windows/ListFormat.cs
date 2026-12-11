// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Runtime.InteropServices;

namespace Yank.Windows;

/// <summary>Joins names the way the person's language does ("A, B and C"), through the ICU list formatter that Windows ships.</summary>
internal static class ListFormat
{
    private const string IcuLibrary = "icu.dll";
    private const int ResultCapacity = 512; // in UTF-16 units, the unit ICU counts
    private const int TerminatorUnits = 1;
    private const int IcuSuccessLimit = 0;

    [DllImport(IcuLibrary, EntryPoint = "ulistfmt_open", CallingConvention = CallingConvention.Cdecl)]
    private static extern IntPtr Open([MarshalAs(UnmanagedType.LPStr)] string locale, ref int status);

    [DllImport(IcuLibrary, EntryPoint = "ulistfmt_format", CharSet = CharSet.Unicode, CallingConvention = CallingConvention.Cdecl)]
    private static extern int Format(IntPtr formatter, IntPtr[] strings, int[] lengths, int count, [Out] char[] result, int capacity, ref int status);

    [DllImport(IcuLibrary, EntryPoint = "ulistfmt_close", CallingConvention = CallingConvention.Cdecl)]
    private static extern void Close(IntPtr formatter);

    public static string Join(IReadOnlyList<string> names)
    {
        if (names.Count <= 1)
        {
            return string.Join("", names);
        }

        try
        {
            return JoinWithIcu(names);
        }
        catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException or InvalidOperationException)
        {
            Log.Write("ListFormat", ex);
            return string.Join(", ", names.Take(names.Count - 1)) + " and " + names[^1];
        }
    }

    private static string JoinWithIcu(IReadOnlyList<string> names)
    {
        // ICU reads the status on the way in and does nothing when it already holds an error, so it starts at zero.
        var status = 0;
        var formatter = Open(CultureInfo.CurrentCulture.Name.Replace('-', '_'), ref status);
        if (status > IcuSuccessLimit || formatter == IntPtr.Zero)
        {
            throw new InvalidOperationException("ICU could not open a list formatter, error " + status.ToString(CultureInfo.InvariantCulture));
        }

        var pointers = new IntPtr[names.Count];
        try
        {
            for (var i = 0; i < names.Count; i++)
            {
                pointers[i] = Marshal.StringToHGlobalUni(names[i]);
            }

            var result = new char[ResultCapacity + TerminatorUnits];
            var length = Format(formatter, pointers, names.Select(static name => name.Length).ToArray(), names.Count, result, ResultCapacity, ref status);
            if (status > IcuSuccessLimit)
            {
                throw new InvalidOperationException("ICU could not join the names, error " + status.ToString(CultureInfo.InvariantCulture));
            }

            return new string(result, 0, length);
        }
        finally
        {
            foreach (var pointer in pointers)
            {
                if (pointer != IntPtr.Zero)
                {
                    Marshal.FreeHGlobal(pointer);
                }
            }

            Close(formatter);
        }
    }
}

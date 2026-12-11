// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using Windows.System.Power;

namespace Yank.Windows;

/// <summary>
/// Says whether the computer is under pressure that a closed lid should not be allowed to make worse: battery saver is on, or a
/// thermal zone reports a temperature above <see cref="MaxCelsius"/>. The temperature comes from the Windows performance counters
/// (Thermal Zone Information); a computer that does not report one is judged by battery saver alone.
/// </summary>
internal static class HeatGuard
{
    public const double MaxCelsius = 90;

    private const string TemperatureCounter = "\\Thermal Zone Information(*)\\Temperature";
    private const double KelvinOffset = 273.15;
    private const uint FormatDouble = 0x00000200;
    private const uint MoreData = 0x800007D2;
    private const int ItemBytes = 24;
    private const int ValueOffset = 16;

    [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
    private static extern uint PdhOpenQuery(string? dataSource, nint userData, out nint query);

    [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
    private static extern uint PdhAddEnglishCounter(nint query, string path, nint userData, out nint counter);

    [DllImport("pdh.dll")]
    private static extern uint PdhCollectQueryData(nint query);

    [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
    private static extern uint PdhGetFormattedCounterArray(nint counter, uint format, ref uint bufferSize, out uint itemCount, nint buffer);

    [DllImport("pdh.dll")]
    private static extern uint PdhCloseQuery(nint query);

    /// <summary>The reason to let go of the hold, or null when there is none.</summary>
    public static string? Pressure()
    {
        if (PowerManager.EnergySaverStatus == EnergySaverStatus.On)
        {
            return "battery saver is on";
        }

        return HottestCelsius() is { } hottest && hottest > MaxCelsius ? "the computer is hot" : null;
    }

    /// <summary>The highest temperature any thermal zone reports, or null when Windows reports none.</summary>
    private static double? HottestCelsius()
    {
        if (PdhOpenQuery(null, 0, out var query) != 0)
        {
            return null;
        }

        try
        {
            if (PdhAddEnglishCounter(query, TemperatureCounter, 0, out var counter) != 0 || PdhCollectQueryData(query) != 0)
            {
                return null;
            }

            uint size = 0;
            if (PdhGetFormattedCounterArray(counter, FormatDouble, ref size, out _, 0) != MoreData)
            {
                return null;
            }

            var buffer = Marshal.AllocHGlobal((int)size);
            try
            {
                if (PdhGetFormattedCounterArray(counter, FormatDouble, ref size, out var count, buffer) != 0 || count == 0)
                {
                    return null;
                }

                var hottest = double.MinValue;
                for (var index = 0; index < count; index++)
                {
                    var bits = Marshal.ReadInt64(buffer, (index * ItemBytes) + ValueOffset);
                    hottest = Math.Max(hottest, BitConverter.Int64BitsToDouble(bits) - KelvinOffset);
                }

                return hottest;
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
        }
        finally
        {
            PdhCloseQuery(query);
        }
    }
}

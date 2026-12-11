// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Runtime.InteropServices;

namespace Yank.Windows;

/// <summary>
/// Lets the computer keep working with the lid closed while it is on power, by setting the plugged-in lid action
/// to "do nothing". The battery setting is not touched. The setting that was there is written to a marker file
/// first, so it is put back when the work ends, when Yank quits and on the next start after a crash or power loss.
/// </summary>
internal static class LidPolicy
{
    private const uint LidDoNothing = 0;
    private const uint Success = 0;
    private const char MarkerSeparator = '|';
    private static readonly Guid SystemButtonSubgroup = new("4f971e89-eebd-4455-a8de-9e59040e7347");
    private static readonly Guid LidCloseAction = new("5ca83367-6e45-459f-a27b-476b1d01c936");

    private static string MarkerPath => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Yank", "lid-action.txt");

    [DllImport("powrprof.dll")]
    private static extern uint PowerGetActiveScheme(nint userRootPowerKey, out nint activePolicyGuid);

    [DllImport("powrprof.dll")]
    private static extern uint PowerReadACValueIndex(nint rootPowerKey, ref Guid schemeGuid, ref Guid subGroupGuid, ref Guid powerSettingGuid, out uint acValueIndex);

    [DllImport("powrprof.dll")]
    private static extern uint PowerWriteACValueIndex(nint rootPowerKey, ref Guid schemeGuid, ref Guid subGroupGuid, ref Guid powerSettingGuid, uint acValueIndex);

    [DllImport("powrprof.dll")]
    private static extern uint PowerSetActiveScheme(nint userRootPowerKey, ref Guid schemeGuid);

    [DllImport("kernel32.dll")]
    private static extern nint LocalFree(nint memory);

    public static bool IsEngaged => File.Exists(MarkerPath);

    /// <summary>Sets the plugged-in lid action to do nothing. Throws with a message for the person when Windows refuses.</summary>
    public static void Engage()
    {
        if (IsEngaged)
        {
            return;
        }

        var scheme = ActiveScheme();
        var subgroup = SystemButtonSubgroup;
        var setting = LidCloseAction;
        Check(PowerReadACValueIndex(0, ref scheme, ref subgroup, ref setting, out var original));
        Marker(() =>
        {
            Directory.CreateDirectory(Path.GetDirectoryName(MarkerPath)!);
            File.WriteAllText(MarkerPath, scheme.ToString() + MarkerSeparator + original.ToString(CultureInfo.InvariantCulture));
        });
        try
        {
            Write(scheme, LidDoNothing);
        }
        catch (InvalidOperationException)
        {
            UndoFailedEngage();
            throw;
        }
    }

    /// <summary>Puts the lid action back after a change that failed half way. When that fails too, the note stays so the next restore tries again.</summary>
    private static void UndoFailedEngage()
    {
        try
        {
            Restore();
        }
        catch (InvalidOperationException)
        {
            // The note file stays, so the next Restore tries again; the caller reports the first failure.
        }
    }

    /// <summary>Puts the setting back to what it was. Does nothing when Yank has not changed it.</summary>
    public static void Restore()
    {
        if (!File.Exists(MarkerPath))
        {
            return;
        }

        var saved = string.Empty;
        Marker(() => saved = File.ReadAllText(MarkerPath));
        var parts = saved.Split(MarkerSeparator);
        if (parts.Length != 2 || !Guid.TryParse(parts[0], out var scheme) || !uint.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out var original))
        {
            throw new InvalidOperationException("Yank could not read the saved lid setting. Check Power options in Windows.");
        }

        Write(scheme, original);
        Marker(() => File.Delete(MarkerPath));
    }

    /// <summary>Runs a change to the marker file; a file problem becomes the one error the callers know.</summary>
    private static void Marker(Action change)
    {
        try
        {
            change();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            throw new InvalidOperationException("Yank could not keep its note of the lid setting (" + ex.Message + ").", ex);
        }
    }

    private static void Write(Guid scheme, uint value)
    {
        var subgroup = SystemButtonSubgroup;
        var setting = LidCloseAction;
        Check(PowerWriteACValueIndex(0, ref scheme, ref subgroup, ref setting, value));
        var active = ActiveScheme();
        Check(PowerSetActiveScheme(0, ref active));
    }

    private static Guid ActiveScheme()
    {
        Check(PowerGetActiveScheme(0, out var pointer));
        try
        {
            return Marshal.PtrToStructure<Guid>(pointer);
        }
        finally
        {
            LocalFree(pointer);
        }
    }

    private static void Check(uint result)
    {
        if (result != Success)
        {
            throw new InvalidOperationException("Windows would not change the lid setting (code " + result.ToString(CultureInfo.InvariantCulture) + ").");
        }
    }
}

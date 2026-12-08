// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Windows;

internal static class Paths
{
    public static string DataDirectory
    {
        get
        {
            var path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Yank");
            Directory.CreateDirectory(path);
            return path;
        }
    }

    public static string Database => Path.Combine(DataDirectory, "yank.db");
    /// <summary>Copies of saved files made so another app can open them. Emptied at start.</summary>
    public static string OpenedDirectory => Path.Combine(DataDirectory, "opened");
    public static string LogFile => Path.Combine(DataDirectory, "yank.log");
    public static string ActivateFile => Path.Combine(DataDirectory, "activate.txt");
    public static string IconFile => Path.Combine(AppContext.BaseDirectory, "Assets", "icon.png");
    public static string WindowIconFile => Path.Combine(AppContext.BaseDirectory, "Assets", "Yank.ico");
}

internal static class Log
{
    private const long MaxLogBytes = 1024 * 1024;
    private const long KeptLogBytes = MaxLogBytes / 2;
    private const byte Utf8ContinuationMask = 0xC0;
    private const byte Utf8Continuation = 0x80;
    private static readonly object Gate = new();
    private static bool _reporting;

    public static void Write(string context, Exception exception)
    {
        var line = DateTimeOffset.Now.ToString("yyyy-MM-dd HH:mm:ss", System.Globalization.CultureInfo.InvariantCulture)
            + " " + context + ": " + exception;
        lock (Gate)
        {
            try
            {
                var path = Paths.LogFile;
                try
                {
                    Rotate(path);
                }
                catch (Exception rotate)
                {
                    Report("Could not rotate the log (" + rotate.Message + ").");
                }

                File.AppendAllText(path, line + Environment.NewLine);
            }
            catch (Exception write)
            {
                Report("Could not write the log (" + write.Message + "). " + context + ": " + exception.Message);
            }
        }
    }

    private static void Rotate(string path)
    {
        var info = new FileInfo(path);
        if (!info.Exists || info.Length <= MaxLogBytes)
        {
            return;
        }

        using var stream = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.Read);
        if (stream.Length <= MaxLogBytes)
        {
            return;
        }

        var keep = (int)Math.Min(KeptLogBytes, stream.Length);
        stream.Seek(-keep, SeekOrigin.End);
        var buffer = new byte[keep];
        var read = stream.Read(buffer, 0, keep);
        var start = 0;
        while (start < read && (buffer[start] & Utf8ContinuationMask) == Utf8Continuation)
        {
            start++;
        }

        var line = start;
        while (line < read && buffer[line] != (byte)'\n')
        {
            line++;
        }

        if (line < read)
        {
            start = line + 1;
        }

        stream.SetLength(0);
        if (start < read)
        {
            stream.Write(buffer, start, read - start);
        }
    }

    private static void Report(string message)
    {
        if (_reporting)
        {
            return;
        }

        _reporting = true;
        try
        {
            System.Diagnostics.Trace.TraceError(message);
        }
        catch (Exception)
        {
            try
            {
                Console.Error.WriteLine(message);
            }
            catch (Exception)
            {
                // Trace and the error stream both failed, so this line has nowhere to go.
            }
        }
        finally
        {
            _reporting = false;
        }
    }
}

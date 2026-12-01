// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;

namespace Yank.Windows;

internal static class StartMenu
{
    public static IReadOnlyList<IndexedApp> Read()
    {
        var apps = new List<IndexedApp>();
        var roots = new[]
        {
            Environment.GetFolderPath(Environment.SpecialFolder.StartMenu),
            Environment.GetFolderPath(Environment.SpecialFolder.CommonStartMenu),
        };
        foreach (var root in roots)
        {
            if (string.IsNullOrEmpty(root) || !Directory.Exists(root))
            {
                continue;
            }

            IEnumerable<string> links;
            try
            {
                links = Directory.EnumerateFiles(root, "*.lnk", SearchOption.AllDirectories);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                Log.Write("Start menu", ex);
                continue;
            }

            foreach (var link in links)
            {
                var name = Path.GetFileNameWithoutExtension(link);
                if (name.Contains("uninstall", StringComparison.OrdinalIgnoreCase))
                {
                    continue;
                }

                apps.Add(new IndexedApp { Name = name, Path = link, IconPath = ShellLink.IconTarget(link) });
            }
        }

        return apps;
    }
}

internal static class FileIndex
{
    public static IReadOnlyList<IndexedFile> Read()
    {
        var files = new List<IndexedFile>();
        var roots = new (string Path, string Folder)[]
        {
            (Environment.GetFolderPath(Environment.SpecialFolder.Desktop), "Desktop"),
            (Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments), "Documents"),
            (Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads"), "Downloads"),
        };
        foreach (var root in roots)
        {
            if (string.IsNullOrEmpty(root.Path) || !Directory.Exists(root.Path))
            {
                continue;
            }

            Walk(root.Path, root.Folder, 0, files);
            if (files.Count >= Metrics.FileScanCap)
            {
                break;
            }
        }

        return files;
    }

    private static void Walk(string directory, string folder, int depth, List<IndexedFile> files)
    {
        if (depth > Metrics.FileScanDepth || files.Count >= Metrics.FileScanCap)
        {
            return;
        }

        IEnumerable<string> entries;
        try
        {
            entries = Directory.EnumerateFileSystemEntries(directory);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Log.Write("Files", ex);
            return;
        }

        foreach (var entry in entries)
        {
            if (files.Count >= Metrics.FileScanCap)
            {
                return;
            }

            var name = Path.GetFileName(entry);
            if (name.StartsWith('.'))
            {
                continue;
            }

            try
            {
                var attributes = File.GetAttributes(entry);
                if ((attributes & FileAttributes.Hidden) != 0 || (attributes & FileAttributes.System) != 0)
                {
                    continue;
                }

                var directoryEntry = (attributes & FileAttributes.Directory) != 0;
                var modified = directoryEntry ? Directory.GetLastWriteTimeUtc(entry) : File.GetLastWriteTimeUtc(entry);
                var iconPath = entry.EndsWith(".lnk", StringComparison.OrdinalIgnoreCase) ? ShellLink.IconTarget(entry) : entry;
                files.Add(new IndexedFile
                {
                    Name = name,
                    Path = entry,
                    IconPath = iconPath,
                    Folder = folder,
                    Directory = directoryEntry,
                    Modified = new DateTimeOffset(modified).ToUnixTimeSeconds(),
                });
                if (directoryEntry)
                {
                    Walk(entry, folder, depth + 1, files);
                }
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                Log.Write("Files", ex);
            }
        }
    }
}

internal static class ShellLink
{
    public static string IconTarget(string shortcut)
    {
        try
        {
            return Target(shortcut);
        }
        catch (Exception ex)
        {
            Log.Write("Shortcut", ex);
            return shortcut;
        }
    }

    public static string Target(string shortcut)
    {
        var link = (IShellLinkW)new ShellLinkCom();
        try
        {
            ((IPersistFile)link).Load(shortcut, 0);
            var buffer = new System.Text.StringBuilder(1024);
            link.GetPath(buffer, buffer.Capacity, 0, 0);
            var target = buffer.ToString();
            return target.Length == 0 ? shortcut : target;
        }
        finally
        {
            Marshal.ReleaseComObject(link);
        }
    }

    [ComImport]
    [Guid("00021401-0000-0000-C000-000000000046")]
    private class ShellLinkCom
    {
    }

    [ComImport]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    [Guid("000214F9-0000-0000-C000-000000000046")]
    private interface IShellLinkW
    {
        void GetPath([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder path, int capacity, nint findData, uint flags);
        void GetIDList(out nint pidl);
        void SetIDList(nint pidl);
        void GetDescription([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder name, int capacity);
        void SetDescription([MarshalAs(UnmanagedType.LPWStr)] string name);
        void GetWorkingDirectory([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder directory, int capacity);
        void SetWorkingDirectory([MarshalAs(UnmanagedType.LPWStr)] string directory);
        void GetArguments([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder arguments, int capacity);
        void SetArguments([MarshalAs(UnmanagedType.LPWStr)] string arguments);
        void GetHotkey(out short hotkey);
        void SetHotkey(short hotkey);
        void GetShowCmd(out int show);
        void SetShowCmd(int show);
        void GetIconLocation([Out, MarshalAs(UnmanagedType.LPWStr)] System.Text.StringBuilder path, int capacity, out int icon);
        void SetIconLocation([MarshalAs(UnmanagedType.LPWStr)] string path, int icon);
        void SetRelativePath([MarshalAs(UnmanagedType.LPWStr)] string path, uint reserved);
        void Resolve(nint hwnd, uint flags);
        void SetPath([MarshalAs(UnmanagedType.LPWStr)] string path);
    }

    [ComImport]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    [Guid("0000010b-0000-0000-C000-000000000046")]
    private interface IPersistFile
    {
        void GetClassID(out Guid classId);
        [PreserveSig] int IsDirty();
        void Load([MarshalAs(UnmanagedType.LPWStr)] string fileName, uint mode);
        void Save([MarshalAs(UnmanagedType.LPWStr)] string fileName, bool remember);
        void SaveCompleted([MarshalAs(UnmanagedType.LPWStr)] string fileName);
        void GetCurFile([MarshalAs(UnmanagedType.LPWStr)] out string fileName);
    }
}

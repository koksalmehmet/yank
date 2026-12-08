// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Security;
using Microsoft.Win32;

namespace Yank.Windows;

/// <summary>The kind of a file as Windows knows it, from the file's extension.</summary>
internal static class FileTypes
{
    private const string Fallback = "application/octet-stream";
    private const string ContentTypeValue = "Content Type";

    public static string MimeOf(string path)
    {
        var extension = Path.GetExtension(path);
        if (extension.Length == 0)
        {
            return Fallback;
        }

        try
        {
            using var key = Registry.ClassesRoot.OpenSubKey(extension);
            return key?.GetValue(ContentTypeValue) is string type && type.Length > 0 ? type : Fallback;
        }
        catch (Exception ex) when (ex is SecurityException or UnauthorizedAccessException or IOException)
        {
            Log.Write("FileTypes", ex);
            return Fallback;
        }
    }
}

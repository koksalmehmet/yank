// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Security.Cryptography;
using System.Text;

namespace Yank.Core;

/// <summary>One file kept for a saved item: a page's text, a meeting's transcript or a file's content.</summary>
public sealed record SavedFile(string Name, string Sha256, long Length, string Path);

/// <summary>
/// The content of saved items on this device, one folder per item. A file is stored as "name.sha256", so a changed file is a
/// new file next to the old one and nothing is ever rewritten in place.
/// </summary>
public sealed class SavedFileStore
{
    private const int CopyBufferBytes = 256 * 1024;
    private const string IncomingPrefix = ".incoming-";
    private const string PartSuffix = ".part";

    private readonly string _root;

    public SavedFileStore(string root)
    {
        _root = root;
    }

    /// <summary>Takes the bytes of a source into the item's folder and returns the file it became.</summary>
    public SavedFile Add(string id, string name, Stream source)
    {
        var folder = Folder(id);
        Directory.CreateDirectory(folder);
        var incoming = Path.Combine(folder, IncomingPrefix + Guid.NewGuid().ToString("N"));
        try
        {
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            long length = 0;
            using (var output = new FileStream(incoming, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                var buffer = new byte[CopyBufferBytes];
                int read;
                while ((read = source.Read(buffer, 0, buffer.Length)) > 0)
                {
                    hash.AppendData(buffer, 0, read);
                    output.Write(buffer, 0, read);
                    length += read;
                }
            }

            return Adopt(id, name, incoming, SyncCrypto.Hex(hash.GetHashAndReset()), length);
        }
        catch
        {
            File.Delete(incoming);
            throw;
        }
    }

    public SavedFile AddText(string id, string name, string text)
    {
        using var source = new MemoryStream(Encoding.UTF8.GetBytes(text));
        return Add(id, name, source);
    }

    /// <summary>Moves a finished file into place under the name its hash gives it. The file at tempPath is consumed.</summary>
    public SavedFile Adopt(string id, string name, string tempPath, string sha256, long length)
    {
        var target = PathFor(id, name, sha256);
        if (File.Exists(target))
        {
            File.Delete(tempPath);
        }
        else
        {
            File.Move(tempPath, target);
        }

        return new SavedFile(name, sha256, length, target);
    }

    /// <summary>The newest file kept under the name, or null when there is none.</summary>
    public SavedFile? Find(string id, string name)
    {
        var folder = Folder(id);
        if (!Directory.Exists(folder))
        {
            return null;
        }

        var found = new DirectoryInfo(folder).EnumerateFiles(name + ".*")
            .Select(file => (File: file, Sha: ShaOf(file.Name, name)))
            .Where(static entry => entry.Sha is not null)
            .OrderByDescending(static entry => entry.File.LastWriteTimeUtc)
            .FirstOrDefault();
        return found.File is null ? null : new SavedFile(name, found.Sha!, found.File.Length, found.File.FullName);
    }

    public SavedFile? Find(string id, string name, string sha256)
    {
        var path = PathFor(id, name, sha256);
        return File.Exists(path) ? new SavedFile(name, sha256, new FileInfo(path).Length, path) : null;
    }

    public string? ReadText(string id, string name) => Find(id, name) is { } file ? File.ReadAllText(file.Path, Encoding.UTF8) : null;

    public string PathFor(string id, string name, string sha256) => Path.Combine(Folder(id), name + "." + sha256);

    /// <summary>Where a download of the file is kept until it is complete. A later try continues from it.</summary>
    public string PartPath(string id, string name, string sha256)
    {
        Directory.CreateDirectory(Folder(id));
        return PathFor(id, name, sha256) + PartSuffix;
    }

    /// <summary>A new empty path in the item's folder for a file that is still being written.</summary>
    public string NewIncomingPath(string id)
    {
        Directory.CreateDirectory(Folder(id));
        return Path.Combine(Folder(id), IncomingPrefix + Guid.NewGuid().ToString("N"));
    }

    /// <summary>Removes every version of the file except the one with the given hash.</summary>
    public void KeepOnly(string id, string name, string sha256)
    {
        var folder = Folder(id);
        if (!Directory.Exists(folder))
        {
            return;
        }

        foreach (var file in new DirectoryInfo(folder).EnumerateFiles(name + ".*"))
        {
            if (ShaOf(file.Name, name) is { } sha && !string.Equals(sha, sha256, StringComparison.Ordinal))
            {
                file.Delete();
            }
        }
    }

    /// <summary>Removes everything kept for an item.</summary>
    public void Remove(string id)
    {
        var folder = Folder(id);
        if (Directory.Exists(folder))
        {
            Directory.Delete(folder, recursive: true);
        }
    }

    private string Folder(string id)
    {
        if (id.Length != SyncCrypto.IdSize * 2 || !id.All(static c => c is (>= '0' and <= '9') or (>= 'a' and <= 'f')))
        {
            throw new ArgumentException("A saved item id is 32 lowercase hex digits.", nameof(id));
        }

        return Path.Combine(_root, id);
    }

    private static string? ShaOf(string fileName, string name)
    {
        var suffix = fileName[(name.Length + 1)..];
        return suffix.Length == SyncCrypto.KeySize * 2 && suffix.All(static c => c is (>= '0' and <= '9') or (>= 'a' and <= 'f')) ? suffix : null;
    }
}

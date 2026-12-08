// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;

namespace Yank.Core;

public sealed class SpeechModelException : Exception
{
    public SpeechModelException(string message)
        : base(message)
    {
    }

    public SpeechModelException(string message, Exception inner)
        : base(message, inner)
    {
    }
}

/// <summary>The speech models kept on this computer. Downloads are checked against the list's SHA-256 before they count.</summary>
public sealed class SpeechModelStore
{
    private const string PartialSuffix = ".part";
    private const string ModelsFolder = "models";
    private const int CopyBufferBytes = 1 << 20;
    private const long SpaceMarginBytes = 64L * 1024 * 1024;
    private const int ProgressStepBytes = 1 << 20;

    private static readonly HttpClient Http = new(new SocketsHttpHandler { AllowAutoRedirect = true, MaxAutomaticRedirections = 5 }) { Timeout = Timeout.InfiniteTimeSpan };

    private readonly string _directory;

    public SpeechModelStore(string speechDirectory)
    {
        _directory = Path.Combine(speechDirectory, ModelsFolder);
    }

    public bool IsInstalled(SpeechModelEntry entry) => File.Exists(PathFor(entry)) && new FileInfo(PathFor(entry)).Length == entry.Bytes;

    /// <summary>The file of an installed model, or null when it is not installed.</summary>
    public string? PathOf(string id)
    {
        var entry = SpeechCatalogue.Current.Find(id);
        return entry is not null && IsInstalled(entry) ? PathFor(entry) : null;
    }

    public IReadOnlyList<SpeechModelEntry> Installed() => SpeechCatalogue.Current.Models.Where(IsInstalled).ToArray();

    /// <summary>Bytes of a download that stopped part way, so a retry can carry on from there.</summary>
    public long PartialBytes(SpeechModelEntry entry) => File.Exists(PartialPath(entry)) ? new FileInfo(PartialPath(entry)).Length : 0;

    public void Remove(SpeechModelEntry entry)
    {
        foreach (var path in new[] { PathFor(entry), PartialPath(entry) })
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
    }

    /// <summary>
    /// Downloads a model, carrying on from a partial file when there is one. The file counts only after its SHA-256 matches the list.
    /// <paramref name="progress"/> gets the bytes held so far.
    /// </summary>
    public async Task DownloadAsync(SpeechModelEntry entry, IProgress<long> progress, CancellationToken cancellationToken)
    {
        Directory.CreateDirectory(_directory);
        var partial = PartialPath(entry);
        var held = PartialBytes(entry);
        if (held > entry.Bytes)
        {
            File.Delete(partial);
            held = 0;
        }

        var needed = entry.Bytes - held + SpaceMarginBytes;
        if (new DriveInfo(Path.GetPathRoot(Path.GetFullPath(_directory))!).AvailableFreeSpace < needed)
        {
            throw new SpeechModelException("There isn’t enough room for this model.");
        }

        try
        {
            if (held < entry.Bytes)
            {
                await Fetch(entry, partial, held, progress, cancellationToken).ConfigureAwait(false);
            }

            var digest = await Sha256Of(partial, cancellationToken).ConfigureAwait(false);
            if (!string.Equals(digest, entry.Sha256, StringComparison.OrdinalIgnoreCase))
            {
                File.Delete(partial);
                throw new SpeechModelException("The download was damaged, so Yank threw it away. Try again.");
            }

            File.Move(partial, PathFor(entry), overwrite: true);
        }
        catch (HttpRequestException ex)
        {
            throw new SpeechModelException("The download didn’t finish. Check your connection and try again.", ex);
        }
        catch (IOException ex)
        {
            throw new SpeechModelException("Yank couldn’t save the model.", ex);
        }
    }

    private static async Task Fetch(SpeechModelEntry entry, string partial, long held, IProgress<long> progress, CancellationToken cancellationToken)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, entry.DownloadUri);
        if (held > 0)
        {
            request.Headers.Range = new RangeHeaderValue(held, null);
        }

        using var response = await Http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken).ConfigureAwait(false);
        var resumed = response.StatusCode == HttpStatusCode.PartialContent;
        if (!response.IsSuccessStatusCode)
        {
            throw new HttpRequestException($"The model server answered {(int)response.StatusCode}.");
        }

        if (held > 0 && !resumed)
        {
            held = 0;
        }

        await using var source = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
        await using var target = new FileStream(partial, resumed ? FileMode.Append : FileMode.Create, FileAccess.Write, FileShare.None, CopyBufferBytes, useAsync: true);
        var buffer = new byte[CopyBufferBytes];
        var total = held;
        var reported = held;
        int read;
        while ((read = await source.ReadAsync(buffer, cancellationToken).ConfigureAwait(false)) > 0)
        {
            await target.WriteAsync(buffer.AsMemory(0, read), cancellationToken).ConfigureAwait(false);
            total += read;
            if (total - reported >= ProgressStepBytes)
            {
                reported = total;
                progress.Report(total);
            }
        }

        progress.Report(total);
    }

    private static async Task<string> Sha256Of(string path, CancellationToken cancellationToken)
    {
        await using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, CopyBufferBytes, useAsync: true);
        var hash = await SHA256.HashDataAsync(stream, cancellationToken).ConfigureAwait(false);
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    private string PathFor(SpeechModelEntry entry) => Path.Combine(_directory, entry.FileName);

    private string PartialPath(SpeechModelEntry entry) => PathFor(entry) + PartialSuffix;
}

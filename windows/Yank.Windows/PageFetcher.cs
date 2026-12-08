// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Net;
using System.Text;
using System.Text.RegularExpressions;

namespace Yank.Windows;

/// <summary>A page as the reader shows it: its title and the readable text, paragraphs joined by a blank line.</summary>
internal sealed record ReadablePage(string Title, string Text);

/// <summary>
/// Fetches a web page from the computer that saves it and cuts it down to its readable text. The text is what the reader shows, what
/// read aloud speaks and what syncs with the page's record; other devices never fetch the page.
/// </summary>
internal static partial class PageFetcher
{
    private const int MaxHtmlBytes = 4 * 1024 * 1024;
    private const int MaxRedirects = 5;
    private const int ReadBufferBytes = 16 * 1024;
    private const int MetaScanBytes = 4096;
    private const int MinParagraphCharacters = 40;
    private const int RequestTimeoutSeconds = 20;
    private const int PageDeadlineSeconds = 30;
    private const int PatternTimeoutMilliseconds = 5000;
    private const string UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Yank";
    private const string AcceptedTypes = "text/html,application/xhtml+xml";

    private static readonly HttpClient Http = new(new SocketsHttpHandler { AllowAutoRedirect = false, UseCookies = false }) { Timeout = TimeSpan.FromSeconds(RequestTimeoutSeconds) };

    static PageFetcher()
    {
        // Pages in older encodings, such as windows-1252, are read through the code pages Windows ships.
        Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
    }

    /// <summary>The page at <paramref name="address"/>, or null when it cannot be fetched or is not a page of text.</summary>
    public static async Task<ReadablePage?> FetchAsync(string address, CancellationToken cancellationToken)
    {
        try
        {
            // The request timeout ends once the headers arrive, so a server that trickles the body needs this limit on the whole page.
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            deadline.CancelAfter(TimeSpan.FromSeconds(PageDeadlineSeconds));
            var html = await DownloadAsync(address, deadline.Token).ConfigureAwait(false);
            return html is null ? null : Extract(html);
        }
        catch (Exception ex) when (ex is HttpRequestException or OperationCanceledException or UriFormatException or IOException or RegexMatchTimeoutException)
        {
            Log.Write("PageFetch", ex);
            return null;
        }
    }

    /// <summary>The title and readable text of an HTML document.</summary>
    public static ReadablePage Extract(string html)
    {
        var titleMatch = OgTitle().Match(html);
        if (!titleMatch.Success)
        {
            titleMatch = TitleTag().Match(html);
        }

        var title = titleMatch.Success ? PlainText(titleMatch.Groups["title"].Value) : "";
        var cleaned = BlocksToDrop().Replace(Comments().Replace(html, ""), "");
        var container = Article().Matches(cleaned).Select(static match => match.Groups[1].Value).MaxBy(static value => value.Length)
            ?? (Main().Match(cleaned) is { Success: true } main ? main.Groups[1].Value : null)
            ?? (Body().Match(cleaned) is { Success: true } body ? body.Groups[1].Value : null)
            ?? cleaned;
        var paragraphs = Block().Matches(container)
            .Select(static match => (Text: PlainText(match.Groups[2].Value), IsHeading: Heading().IsMatch(match.Groups[1].Value)))
            .Where(static paragraph => paragraph.Text.Length > 0 && (paragraph.IsHeading || paragraph.Text.Length >= MinParagraphCharacters))
            .Select(static paragraph => paragraph.Text)
            .ToArray();
        return new ReadablePage(title, paragraphs.Length > 0 ? string.Join("\n\n", paragraphs) : PlainText(container));
    }

    /// <summary>The text of an HTML fragment: tags removed, entities decoded, white space collapsed.</summary>
    private static string PlainText(string fragment) => Spaces().Replace(WebUtility.HtmlDecode(Tag().Replace(fragment, " ")), " ").Trim();

    private static async Task<string?> DownloadAsync(string start, CancellationToken cancellationToken)
    {
        var current = new Uri(start);
        for (var hop = 0; hop <= MaxRedirects; hop++)
        {
            if (current.Scheme is not ("http" or "https"))
            {
                return null;
            }

            using var request = new HttpRequestMessage(HttpMethod.Get, current);
            request.Headers.UserAgent.ParseAdd(UserAgent);
            request.Headers.Accept.ParseAdd(AcceptedTypes);
            using var response = await Http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken).ConfigureAwait(false);
            if (response.StatusCode is HttpStatusCode.MovedPermanently or HttpStatusCode.Found or HttpStatusCode.SeeOther or HttpStatusCode.TemporaryRedirect or HttpStatusCode.PermanentRedirect)
            {
                if (response.Headers.Location is not { } location)
                {
                    return null;
                }

                current = location.IsAbsoluteUri ? location : new Uri(current, location);
                continue;
            }

            var type = response.Content.Headers.ContentType;
            if (response.StatusCode != HttpStatusCode.OK || type?.MediaType is not ("text/html" or "application/xhtml+xml"))
            {
                return null;
            }

            await using var body = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
            var bytes = await ReadBoundedAsync(body, cancellationToken).ConfigureAwait(false);
            return bytes is null ? null : CharsetOf(type.CharSet, bytes).GetString(bytes);
        }

        return null;
    }

    /// <summary>The bytes of the stream, or null when there are more than the page limit.</summary>
    private static async Task<byte[]?> ReadBoundedAsync(Stream source, CancellationToken cancellationToken)
    {
        using var collected = new MemoryStream();
        var buffer = new byte[ReadBufferBytes];
        int read;
        while ((read = await source.ReadAsync(buffer, cancellationToken).ConfigureAwait(false)) > 0)
        {
            if (collected.Length + read > MaxHtmlBytes)
            {
                return null;
            }

            collected.Write(buffer, 0, read);
        }

        return collected.ToArray();
    }

    /// <summary>The character set the server declared, else the one the page declares in its first bytes, else UTF-8.</summary>
    private static Encoding CharsetOf(string? declared, byte[] bytes)
    {
        var name = string.IsNullOrWhiteSpace(declared)
            ? MetaCharset().Match(Encoding.Latin1.GetString(bytes, 0, Math.Min(bytes.Length, MetaScanBytes))) is { Success: true } meta ? meta.Groups[1].Value : null
            : declared.Trim('"');
        try
        {
            return name is null ? Encoding.UTF8 : Encoding.GetEncoding(name);
        }
        catch (ArgumentException)
        {
            return Encoding.UTF8;
        }
    }

    [GeneratedRegex(@"<(script|style|noscript|svg|nav|header|footer|aside|form|iframe|template|select|button)\b[^>]*>.*?</\1\s*>", RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex BlocksToDrop();

    [GeneratedRegex(@"<!--.*?-->", RegexOptions.Singleline | RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex Comments();

    [GeneratedRegex(@"<article\b[^>]*>(.*?)</article\s*>", RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex Article();

    [GeneratedRegex(@"<main\b[^>]*>(.*?)</main\s*>", RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex Main();

    [GeneratedRegex(@"<body\b[^>]*>(.*?)(</body\s*>|$)", RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex Body();

    [GeneratedRegex(@"<(h[1-6]|p|li|blockquote|pre|figcaption)\b[^>]*>(.*?)</\1\s*>", RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex Block();

    [GeneratedRegex(@"^h[1-6]$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex Heading();

    [GeneratedRegex(@"<[^>]+>", RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex Tag();

    [GeneratedRegex(@"<title\b[^>]*>(?<title>.*?)</title\s*>", RegexOptions.IgnoreCase | RegexOptions.Singleline | RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex TitleTag();

    [GeneratedRegex("<meta\\b[^>]*property\\s*=\\s*[\"']og:title[\"'][^>]*content\\s*=\\s*(?:\"(?<title>[^\"]*)\"|'(?<title>[^']*)')[^>]*>", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex OgTitle();

    [GeneratedRegex("<meta\\b[^>]*charset\\s*=\\s*[\"']?([A-Za-z0-9_\\-]+)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex MetaCharset();

    [GeneratedRegex(@"[\s\u00A0]+", RegexOptions.CultureInvariant, PatternTimeoutMilliseconds)]
    private static partial Regex Spaces();
}

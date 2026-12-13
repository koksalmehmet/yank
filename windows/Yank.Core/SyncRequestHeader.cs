namespace Yank.Core;

public sealed class SyncRequestHeader(string name, string value)
{
    public const int Limit = 8;
    private const int ValueLimit = 4096;
    private const string TokenPunctuation = "!#$%&'*+-.^`_|~";

    private static readonly HashSet<string> ReservedNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "Authorization", "DPoP", "Host", "Content-Type", "Content-Length", "Transfer-Encoding",
        "Connection", "Cookie", "Yank-Enrol", "Yank-Salt", "Yank-Epoch", "Yank-OIDC", "If-Match", "If-None-Match",
        "If-Modified-Since", "If-Unmodified-Since", "If-Range", "Origin", "Range",
        "Expect", "Keep-Alive", "TE", "Trailer", "Upgrade", "Yank-Local-Session",
    };

    public string Name { get; } = name;
    public string Value { get; } = value;

    public static void Validate(IReadOnlyList<SyncRequestHeader> headers)
    {
        if (headers.Count > Limit)
        {
            throw new FormatException("Use at most 8 headers.");
        }

        using var request = new HttpRequestMessage();
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var header in headers)
        {
            if (header?.Name is not { Length: > 0 } name
                || !name.All(static c => char.IsAsciiLetterOrDigit(c) || TokenPunctuation.Contains(c)))
            {
                throw new FormatException("Enter a valid HTTP header name.");
            }

            if (ReservedNames.Contains(name)
                || name.StartsWith("Sec-", StringComparison.OrdinalIgnoreCase)
                || name.StartsWith("Proxy-", StringComparison.OrdinalIgnoreCase)
                || !request.Headers.TryAddWithoutValidation(name, ""))
            {
                throw new FormatException("This header name is reserved.");
            }

            if (!names.Add(name))
            {
                throw new FormatException("Each header name can be used only once.");
            }

            if (header.Value is null || header.Value.Length > ValueLimit
                || !header.Value.All(static c => c is >= ' ' and <= '~'))
            {
                throw new FormatException("Use only printable ASCII in a header value, up to 4096 bytes.");
            }
        }
    }
}

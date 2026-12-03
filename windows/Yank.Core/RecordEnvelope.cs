// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Yank.Core;

public sealed record SyncFileDescriptor(byte[] Id, byte[] Key, ulong Length, ulong Chunks, byte[] Sha256)
{
    public string IdHex => SyncCrypto.Hex(Id);

    public bool MatchesContent(long length, ReadOnlySpan<byte> sha256) =>
        length >= 0 && (ulong)length == Length && SyncCrypto.FixedTimeEquals(Sha256, sha256);

    public JsonObject ToJson() => new()
    {
        ["chunks"] = Chunks,
        ["id"] = SyncCrypto.Base64Url(Id),
        ["key"] = SyncCrypto.Base64Url(Key),
        ["length"] = Length,
        ["sha256"] = SyncCrypto.Base64Url(Sha256),
    };

    public static SyncFileDescriptor FromJson(JsonObject obj)
    {
        var idText = obj["id"]?.GetValue<string>() ?? throw new FormatException("File descriptor is missing id.");
        var keyText = obj["key"]?.GetValue<string>() ?? throw new FormatException("File descriptor is missing key.");
        var shaText = obj["sha256"]?.GetValue<string>() ?? throw new FormatException("File descriptor is missing sha256.");
        var length = obj["length"]?.GetValue<ulong>() ?? throw new FormatException("File descriptor is missing length.");
        var chunks = obj["chunks"]?.GetValue<ulong>() ?? throw new FormatException("File descriptor is missing chunks.");

        var id = SyncCrypto.FromBase64Url(idText);
        var key = SyncCrypto.FromBase64Url(keyText);
        var sha256 = SyncCrypto.FromBase64Url(shaText);
        if (id.Length != SyncCrypto.IdSize || key.Length != SyncCrypto.KeySize || sha256.Length != SyncCrypto.KeySize)
        {
            throw new FormatException("File descriptor field has the wrong byte length.");
        }

        var expectedChunks = length == 0 ? 1UL : (length - 1UL) / (ulong)SyncCrypto.FileChunkSize + 1UL;
        if (chunks != expectedChunks)
        {
            throw new FormatException("File descriptor chunk count does not match its length.");
        }

        return new SyncFileDescriptor(id, key, length, chunks, sha256);
    }
}

public sealed record SyncRecordEnvelope(JsonObject Item, IReadOnlyDictionary<string, SyncFileDescriptor> Files)
{
    public byte[] Encode()
    {
        var filesObj = new JsonObject();
        foreach (var pair in Files.OrderBy(entry => entry.Key, Utf8StringComparer.Instance))
        {
            filesObj[pair.Key] = pair.Value.ToJson();
        }

        var root = new JsonObject
        {
            ["files"] = filesObj,
            ["item"] = Item.DeepClone(),
            ["v"] = (int)SyncCrypto.Version,
        };
        return CanonicalJson.SerializeToUtf8Bytes(root);
    }

    public static SyncRecordEnvelope Decode(ReadOnlySpan<byte> bytes)
    {
        var node = JsonNode.Parse(bytes) as JsonObject ?? throw new FormatException("Record envelope must be a JSON object.");
        var version = node["v"]?.GetValue<int>() ?? throw new FormatException("Record envelope is missing version.");
        if (version != SyncCrypto.Version)
        {
            throw new FormatException("Record envelope version is not supported.");
        }

        var item = node["item"] as JsonObject ?? throw new FormatException("Record envelope is missing item object.");
        var filesNode = node["files"] as JsonObject ?? throw new FormatException("Record envelope is missing files object.");
        var files = new Dictionary<string, SyncFileDescriptor>(StringComparer.Ordinal);
        foreach (var pair in filesNode)
        {
            if (pair.Value is not JsonObject descObj)
            {
                throw new FormatException("File descriptor must be a JSON object.");
            }

            files[pair.Key] = SyncFileDescriptor.FromJson(descObj);
        }

        return new SyncRecordEnvelope((JsonObject)item.DeepClone(), files);
    }

    public static string SerializeDescriptors(IReadOnlyDictionary<string, SyncFileDescriptor> files)
    {
        var obj = new JsonObject();
        foreach (var pair in files.OrderBy(entry => entry.Key, Utf8StringComparer.Instance))
        {
            obj[pair.Key] = pair.Value.ToJson();
        }

        return Encoding.UTF8.GetString(CanonicalJson.SerializeToUtf8Bytes(obj));
    }

    public static Dictionary<string, SyncFileDescriptor> DeserializeDescriptors(string json)
    {
        var result = new Dictionary<string, SyncFileDescriptor>(StringComparer.Ordinal);
        if (string.IsNullOrWhiteSpace(json))
        {
            return result;
        }

        if (JsonNode.Parse(json) is not JsonObject obj)
        {
            return result;
        }

        foreach (var pair in obj)
        {
            if (pair.Value is JsonObject desc)
            {
                result[pair.Key] = SyncFileDescriptor.FromJson(desc);
            }
        }

        return result;
    }
}

public static class CanonicalJson
{
    private static readonly JsonWriterOptions WriterOptions = new()
    {
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        Indented = false,
    };

    public static byte[] SerializeToUtf8Bytes(JsonNode? node)
    {
        using var stream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(stream, WriterOptions))
        {
            WriteNode(writer, node);
        }

        return stream.ToArray();
    }

    public static string Serialize(JsonNode? node) => Encoding.UTF8.GetString(SerializeToUtf8Bytes(node));

    private static void WriteNode(Utf8JsonWriter writer, JsonNode? node)
    {
        switch (node)
        {
            case null:
                writer.WriteNullValue();
                break;
            case JsonObject obj:
                writer.WriteStartObject();
                foreach (var pair in obj.OrderBy(entry => entry.Key, Utf8StringComparer.Instance))
                {
                    writer.WritePropertyName(pair.Key);
                    WriteNode(writer, pair.Value);
                }

                writer.WriteEndObject();
                break;
            case JsonArray array:
                writer.WriteStartArray();
                foreach (var item in array)
                {
                    WriteNode(writer, item);
                }

                writer.WriteEndArray();
                break;
            case JsonValue value:
                value.WriteTo(writer);
                break;
            default:
                node.WriteTo(writer);
                break;
        }
    }
}

internal sealed class Utf8StringComparer : IComparer<string>
{
    public static Utf8StringComparer Instance { get; } = new();

    public int Compare(string? x, string? y)
    {
        if (ReferenceEquals(x, y))
        {
            return 0;
        }

        if (x is null)
        {
            return -1;
        }

        if (y is null)
        {
            return 1;
        }

        return Encoding.UTF8.GetBytes(x).AsSpan().SequenceCompareTo(Encoding.UTF8.GetBytes(y));
    }
}

public static class TextCapturePlan
{
    public const int InlineLimitBytes = 50_000;
    public const int PreviewCharacters = 500;
    public const int MaxTextFileBytes = YankDatabase.MaxTextBytes;
    private const char SearchSeparator = '\u001F';
    private const int MinTokenLength = 2;
    private const int MaxTokenLength = 64;
    private const int MaxTokens = 8_192;

    public static void Apply(ClipRecord clip, string fullText)
    {
        var byteCount = Encoding.UTF8.GetByteCount(fullText);
        var preview = fullText.Length <= PreviewCharacters ? fullText : fullText[..PreviewCharacters];
        if (byteCount <= InlineLimitBytes)
        {
            clip.Body = fullText;
            clip.TextBlob = null;
            clip.IsTruncated = false;
            clip.OriginalSizeBytes = null;
            clip.SearchIndex = null;
        }
        else if (byteCount <= MaxTextFileBytes)
        {
            clip.Body = preview;
            clip.TextBlob = Encoding.UTF8.GetBytes(fullText);
            clip.IsTruncated = false;
            clip.OriginalSizeBytes = byteCount;
            clip.SearchIndex = BuildSearchIndex(fullText);
        }
        else
        {
            clip.Body = preview;
            clip.TextBlob = null;
            clip.IsTruncated = true;
            clip.OriginalSizeBytes = byteCount;
            clip.SearchIndex = null;
        }
    }

    public static string? BuildSearchIndex(string text)
    {
        var tokens = new HashSet<string>(StringComparer.Ordinal);
        var current = new StringBuilder(MaxTokenLength);

        void Flush()
        {
            if (current.Length >= MinTokenLength)
            {
                tokens.Add(current.ToString());
            }

            current.Clear();
        }

        foreach (var rune in text.ToLowerInvariant().EnumerateRunes())
        {
            if (Rune.IsLetterOrDigit(rune))
            {
                if (current.Length < MaxTokenLength)
                {
                    current.Append(rune.ToString());
                }
            }
            else
            {
                Flush();
                if (tokens.Count >= MaxTokens)
                {
                    break;
                }
            }
        }

        if (tokens.Count < MaxTokens)
        {
            Flush();
        }

        if (tokens.Count == 0)
        {
            return null;
        }

        var ordered = tokens.OrderBy(token => token, StringComparer.Ordinal);
        return SearchSeparator + string.Join(SearchSeparator, ordered) + SearchSeparator;
    }

    public static string FirstLine(string text, int limit = 80)
    {
        var line = text.Split('\n', 2)[0].Trim();
        return line.Length <= limit ? line : line[..limit];
    }

    public static bool IsLink(string text)
    {
        var trimmed = text.Trim();
        return Uri.TryCreate(trimmed, UriKind.Absolute, out var uri)
            && uri.Scheme is "http" or "https"
            && !trimmed.Contains(' ')
            && !trimmed.Contains('\n')
            && !trimmed.Contains('\r');
    }
}

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Text.Json.Nodes;

namespace Yank.Core;

/// <summary>One model in the speech model list: the exact file to download and what it must hash to.</summary>
public sealed record SpeechModelEntry(
    string Id,
    string Name,
    string Family,
    string Repository,
    string Revision,
    string File,
    long Bytes,
    string Sha256,
    IReadOnlyList<string>? Languages,
    bool Streams,
    bool Desktop,
    string? StoredAs,
    string? Role)
{
    private const string DiarizeRole = "diarize";
    private const string GgufSuffix = ".gguf";
    private const string DownloadHost = "https://huggingface.co";

    /// <summary>The name the file has on this computer.</summary>
    public string FileName => StoredAs ?? File;

    /// <summary>A model that tells speakers apart, not one that writes speech down.</summary>
    public bool SeparatesSpeakers => Role == DiarizeRole;

    /// <summary>The engine opens GGUF files only, so anything else in the list is not offered.</summary>
    public bool IsUsable => File.EndsWith(GgufSuffix, StringComparison.Ordinal);

    /// <summary>Whether the model understands every language. A list means only those codes.</summary>
    public bool IsMultilingual => Languages is null;

    public Uri DownloadUri => new($"{DownloadHost}/{Repository}/resolve/{Revision}/{File}");

    public bool Understands(string language) => Languages is null || Languages.Contains(language, StringComparer.OrdinalIgnoreCase);
}

/// <summary>The list of speech models Yank can download, embedded from docs/speech-models.json.</summary>
public sealed class SpeechCatalogue
{
    private const string ResourceName = "speech-models.json";

    private static readonly Lazy<SpeechCatalogue> Bundled = new(Load);

    private SpeechCatalogue(IReadOnlyList<SpeechModelEntry> models, string defaultModel, string defaultSpeakerModel)
    {
        Models = models;
        DefaultModel = defaultModel;
        DefaultSpeakerModel = defaultSpeakerModel;
    }

    public static SpeechCatalogue Current => Bundled.Value;

    /// <summary>The models a computer can use, for writing speech down first, then for telling speakers apart.</summary>
    public IReadOnlyList<SpeechModelEntry> Models { get; }

    public string DefaultModel { get; }

    public string DefaultSpeakerModel { get; }

    public IReadOnlyList<SpeechModelEntry> Transcribers => Models.Where(static model => !model.SeparatesSpeakers).ToArray();

    public SpeechModelEntry? Find(string id) => Models.FirstOrDefault(model => model.Id == id);

    private static SpeechCatalogue Load()
    {
        using var stream = typeof(SpeechCatalogue).Assembly.GetManifestResourceStream(ResourceName)
            ?? throw new InvalidOperationException("The speech model list is missing from Yank.");
        var root = JsonNode.Parse(stream) as JsonObject ?? throw new FormatException("The speech model list is not an object.");
        var models = (root["models"] as JsonArray ?? throw new FormatException("The speech model list has no models.")).Select(static node => Read(node as JsonObject ?? throw new FormatException("A speech model is not an object.")))
            .Where(static model => model.Desktop && model.IsUsable)
            .ToArray();
        var defaults = root["defaults"] as JsonObject ?? throw new FormatException("The speech model list has no defaults.");
        return new SpeechCatalogue(models, Text(defaults, "desktop"), Text(defaults, "diarize"));
    }

    private static SpeechModelEntry Read(JsonObject node)
    {
        IReadOnlyList<string>? languages = null;
        if (node["languages"] is JsonArray array)
        {
            languages = array.Select(static item => item!.GetValue<string>()).ToArray();
        }

        return new SpeechModelEntry(
            Text(node, "id"),
            Text(node, "name"),
            Text(node, "family"),
            Text(node, "repository"),
            Text(node, "revision"),
            Text(node, "file"),
            node["bytes"]!.GetValue<long>(),
            Text(node, "sha256"),
            languages,
            node["streams"]!.GetValue<bool>(),
            node["desktop"]!.GetValue<bool>(),
            node["storedAs"]?.GetValue<string>(),
            node["role"]?.GetValue<string>());
    }

    private static string Text(JsonObject node, string key) => node[key]?.GetValue<string>() ?? throw new FormatException($"The speech model list is missing {key}.");
}

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Yank.Windows;

internal sealed class SpeechProviderException : Exception
{
    public SpeechProviderException(string message)
        : base(message)
    {
    }
}

internal sealed record SpeechProviderAddress(string Base, string Host);

internal sealed record SpeechProviderSettings(SpeechProviderAddress Address, string Model, string? Key);

internal static class SpeechProvider
{
    public const string DefaultModel = "whisper-1";
    public const string WavContentType = "audio/wav";
    public const string Mp4ContentType = "audio/mp4";

    private const int TimeoutSeconds = 180;
    private const string TranscriptionsPath = "/audio/transcriptions";
    private const int WavHeaderBytes = 44;
    private const int WavBitsPerSample = 16;
    private const float WavScale = 32767f;
    private const int HttpUnauthorized = 401;
    private const int HttpForbidden = 403;

    private static readonly HttpClient Http = new(new SocketsHttpHandler { AllowAutoRedirect = false, UseCookies = false })
    {
        Timeout = TimeSpan.FromSeconds(TimeoutSeconds),
    };

    public static SpeechProviderAddress? ParseAddress(string address)
    {
        if (!Uri.TryCreate(address.Trim(), UriKind.Absolute, out var uri))
        {
            return null;
        }

        var secure = uri.Scheme == Uri.UriSchemeHttps;
        var local = uri.Scheme == Uri.UriSchemeHttp && uri.IsLoopback;
        if ((!secure && !local) || uri.Host.Length == 0 || uri.UserInfo.Length > 0 || uri.Query.Length > 0 || uri.Fragment.Length > 0)
        {
            return null;
        }

        return new SpeechProviderAddress(uri.GetLeftPart(UriPartial.Authority) + uri.AbsolutePath.TrimEnd('/'), uri.Authority);
    }

    public static bool IsValidKey(string key) => key.All(static character => character is >= '!' and <= '~');

    public static async Task<string> TranscribeAsync(
        SpeechProviderSettings provider,
        byte[] audio,
        string fileName,
        string contentType,
        string? language,
        IReadOnlyList<VocabularyTerm> vocabulary,
        CancellationToken cancellationToken)
    {
        using var form = new MultipartFormDataContent();
        var file = new ByteArrayContent(audio);
        file.Headers.ContentType = new MediaTypeHeaderValue(contentType);
        form.Add(file, "file", fileName);
        form.Add(new StringContent(provider.Model), "model");
        if (!string.IsNullOrEmpty(language))
        {
            form.Add(new StringContent(language.Split('-')[0].ToLowerInvariant()), "language");
        }

        if (vocabulary.Count > 0)
        {
            form.Add(new StringContent(string.Join(", ", vocabulary.Select(static term => term.Term))), "prompt");
        }

        using var request = new HttpRequestMessage(HttpMethod.Post, provider.Address.Base + TranscriptionsPath) { Content = form };
        if (!string.IsNullOrEmpty(provider.Key))
        {
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", provider.Key);
        }

        HttpResponseMessage response;
        try
        {
            response = await Http.SendAsync(request, cancellationToken).ConfigureAwait(false);
        }
        catch (Exception ex) when ((ex is HttpRequestException or TaskCanceledException) && !cancellationToken.IsCancellationRequested)
        {
            throw new SpeechProviderException("Could not reach " + provider.Address.Host + ".");
        }

        using (response)
        {
            var status = (int)response.StatusCode;
            if (status is HttpUnauthorized or HttpForbidden)
            {
                throw new SpeechProviderException(provider.Address.Host + " did not accept the API key.");
            }

            if (!response.IsSuccessStatusCode)
            {
                throw new SpeechProviderException(provider.Address.Host + " could not answer (" + status + ").");
            }

            try
            {
                var body = await response.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
                if (JsonNode.Parse(body) is JsonObject reply && reply["text"] is JsonValue value && value.TryGetValue<string>(out var text))
                {
                    return text.Trim();
                }
            }
            catch (Exception ex) when (ex is JsonException or HttpRequestException or IOException)
            {
                throw new SpeechProviderException(provider.Address.Host + " sent no text.");
            }

            throw new SpeechProviderException(provider.Address.Host + " sent no text.");
        }
    }

    public static byte[] EncodeWav(float[] pcm)
    {
        var dataBytes = pcm.Length * 2;
        var bytes = new byte[WavHeaderBytes + dataBytes];
        using (var writer = new BinaryWriter(new MemoryStream(bytes)))
        {
            writer.Write("RIFF"u8);
            writer.Write(WavHeaderBytes - 8 + dataBytes);
            writer.Write("WAVE"u8);
            writer.Write("fmt "u8);
            writer.Write(16);
            writer.Write((short)1);
            writer.Write((short)1);
            writer.Write(SpeechEngine.SampleRate);
            writer.Write(SpeechEngine.SampleRate * 2);
            writer.Write((short)2);
            writer.Write((short)WavBitsPerSample);
            writer.Write("data"u8);
            writer.Write(dataBytes);
            foreach (var sample in pcm)
            {
                writer.Write((short)Math.Clamp(sample * WavScale, short.MinValue, short.MaxValue));
            }
        }

        return bytes;
    }
}

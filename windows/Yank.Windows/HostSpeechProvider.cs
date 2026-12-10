// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

namespace Yank.Windows;

internal sealed partial class Host
{
    private const string KeyProviderUse = "speech.provider.use";
    private const string KeyProviderAddress = "speech.provider.address";
    private const string KeyProviderModel = "speech.provider.model";
    private const string KeyProviderKey = "speech.provider.key";
    private const string BadProviderAddress = "Use an https address, or http for this PC.";
    private const string BadProviderKey = "Enter an API key without spaces or line breaks.";
    private const string KeyNotKept = "Windows could not keep the API key.";
    private const string FallbackNotice = "Your speech provider did not answer, so Yank used this PC’s speech model.";
    private const long MaxProviderMemoBytes = 25_000_000;
    private const string ProviderMemoTooLarge = "This voice memo exceeds the speech provider’s 25 MB limit.";
    private const int VoiceSliceSeconds = 50;
    private const int VoiceQuietSearchSeconds = 4;
    private const int VoiceQuietWindowMilliseconds = 200;
    private const float PcmShortScale = 32768f;

    private readonly object _providerGate = new();
    private int _providerFallbackNoted;

    public string ProviderAddress => Database.GetSetting(KeyProviderAddress) ?? "";

    public string ProviderModelEntry => Database.GetSetting(KeyProviderModel) ?? "";

    public bool ProviderKeyKept => !string.IsNullOrEmpty(Database.GetSetting(KeyProviderKey));

    public bool ProviderConfigured => SpeechProvider.ParseAddress(ProviderAddress) is not null;

    public string ProviderHost => SpeechProvider.ParseAddress(ProviderAddress)?.Host ?? "";

    public bool ProviderSwitchOn => Database.GetSetting(KeyProviderUse) == "1";

    public bool UseProviderSpeech => ProviderSwitchOn && ProviderConfigured;

    public bool SpeechAvailable => SpeechReady || UseProviderSpeech;

    public void SetUseProviderSpeech(bool use)
    {
        Database.SetSetting(KeyProviderUse, use ? "1" : "0");
        Interlocked.Exchange(ref _providerFallbackNoted, 0);
        Changed?.Invoke();
    }

    public string? SaveSpeechProvider(string address, string model, string key)
    {
        string? error;
        lock (_providerGate)
        {
            error = StoreSpeechProvider(address, model, key);
        }

        if (error is null)
        {
            Interlocked.Exchange(ref _providerFallbackNoted, 0);
            Changed?.Invoke();
        }

        return error;
    }

    private string? StoreSpeechProvider(string address, string model, string key)
    {
        var trimmed = address.Trim();
        if (trimmed.Length == 0)
        {
            Database.DeleteSetting(KeyProviderAddress);
            Database.DeleteSetting(KeyProviderModel);
            Database.DeleteSetting(KeyProviderKey);
            return null;
        }

        if (SpeechProvider.ParseAddress(trimmed) is not { } nextAddress)
        {
            return BadProviderAddress;
        }

        var secret = key.Trim();
        if (!SpeechProvider.IsValidKey(secret))
        {
            return BadProviderKey;
        }

        string? protectedKey = null;
        if (secret.Length > 0)
        {
            try
            {
                protectedKey = Secrets.Protect(Encoding.UTF8.GetBytes(secret));
            }
            catch (InvalidOperationException ex)
            {
                Log.Write("SpeechProvider", ex);
                return KeyNotKept;
            }
        }

        if (SpeechProvider.ParseAddress(ProviderAddress) is not { } previousAddress
            || Uri.Compare(new Uri(previousAddress.Base), new Uri(nextAddress.Base), UriComponents.SchemeAndServer,
                UriFormat.SafeUnescaped, StringComparison.OrdinalIgnoreCase) != 0)
        {
            Database.DeleteSetting(KeyProviderKey);
        }

        Database.SetSetting(KeyProviderAddress, trimmed);
        if (protectedKey is not null)
        {
            Database.SetSetting(KeyProviderKey, protectedKey);
        }

        if (model.Trim().Length == 0)
        {
            Database.DeleteSetting(KeyProviderModel);
        }
        else
        {
            Database.SetSetting(KeyProviderModel, model.Trim());
        }

        return null;
    }

    private SpeechProviderSettings? ProviderForSpeech()
    {
        lock (_providerGate)
        {
            if (!ProviderSwitchOn || SpeechProvider.ParseAddress(ProviderAddress) is not { } address)
            {
                return null;
            }

            string? key = null;
            if (Database.GetSetting(KeyProviderKey) is { Length: > 0 } stored)
            {
                try
                {
                    key = Encoding.UTF8.GetString(Secrets.Unprotect(stored));
                }
                catch (Exception ex) when (ex is CryptographicException or FormatException or InvalidOperationException)
                {
                    Log.Write("SpeechProvider", ex);
                }
            }

            var model = ProviderModelEntry;
            return new SpeechProviderSettings(address, model.Length > 0 ? model : SpeechProvider.DefaultModel, key);
        }
    }

    private async Task<string?> TryProviderAsync(SpeechProviderSettings provider, HttpContent audio, string fileName, string contentType, string? language, IReadOnlyList<VocabularyTerm> vocabulary)
    {
        try
        {
            var text = await SpeechProvider.TranscribeAsync(provider, audio, fileName, contentType, language, vocabulary, CancellationToken.None).ConfigureAwait(false);
            Interlocked.Exchange(ref _providerFallbackNoted, 0);
            return text;
        }
        catch (SpeechProviderException ex)
        {
            Log.Write("SpeechProvider", ex);
            var fallback = SpeechReady;
            if (Interlocked.Exchange(ref _providerFallbackNoted, 1) == 0)
            {
                var message = fallback ? FallbackNotice : ex.Message;
                _queue.TryEnqueue(() => ShowHud(message, undo: false));
            }

            if (!fallback)
            {
                throw new SpeechException(ex.Message, ex);
            }

            return null;
        }
    }

    private string? SpokenLanguage() => Synced.SpeechLanguage == SyncedSettings.AutoLanguage ? null : Synced.SpeechLanguage;

    private async Task<SpokenText> TranscribeDictationAsync(float[] pcm)
    {
        var language = SpokenLanguage();
        var vocabulary = Synced.Vocabulary;
        if (ProviderForSpeech() is { } provider)
        {
            var text = await TryProviderAsync(provider, new ByteArrayContent(SpeechProvider.EncodeWav(pcm)), "speech.wav", SpeechProvider.WavContentType, language, vocabulary).ConfigureAwait(true);
            if (text is not null)
            {
                return new SpokenText(text, []);
            }
        }

        var model = SpeechModel ?? throw new SpeechException("Add a speech model in Settings to dictate.");
        var path = SpeechModels.PathOf(model.Id) ?? throw new SpeechException("Add a speech model in Settings to dictate.");
        return await Task.Run(() => Engine.Transcribe(pcm, model.Id, path, language, vocabulary)).ConfigureAwait(true);
    }

    private async Task<IReadOnlyList<SpokenSegment>> TranscribeMeetingChunkAsync(float[] pcm, long startMs, bool tellSpeakers)
    {
        if (pcm.Length < SpeechEngine.MinimumSamples)
        {
            return [];
        }

        var language = SpokenLanguage();
        var vocabulary = Synced.Vocabulary;
        if (ProviderForSpeech() is { } provider)
        {
            var text = await TryProviderAsync(provider, new ByteArrayContent(SpeechProvider.EncodeWav(pcm)), "speech.wav", SpeechProvider.WavContentType, language, vocabulary).ConfigureAwait(false);
            if (text is not null)
            {
                if (tellSpeakers)
                {
                    Engine.FollowSpeakers(pcm);
                }

                var endMs = startMs + ((long)pcm.Length * 1000 / SpeechEngine.SampleRate);
                var speaker = tellSpeakers ? Engine.SpeakerAt(startMs, endMs) : null;
                return text.Length == 0 ? [] : [new SpokenSegment(speaker, startMs, endMs, text)];
            }
        }

        var model = SpeechModel ?? throw new SpeechException("Add a speech model in Settings to record a meeting.");
        var path = SpeechModels.PathOf(model.Id) ?? throw new SpeechException("Add a speech model in Settings to record a meeting.");
        return await Task.Run(() => Engine.TranscribeChunk(pcm, startMs, model.Id, path, language, vocabulary, tellSpeakers)).ConfigureAwait(false);
    }

    private async Task<string?> TranscribeMemoAsync(string audioPath, FileStream? pcm)
    {
        var language = SpokenLanguage();
        var vocabulary = Synced.Vocabulary;
        if (ProviderForSpeech() is { } provider)
        {
            using var audio = File.OpenRead(audioPath);
            if (audio.Length > MaxProviderMemoBytes)
            {
                ShowHud(ProviderMemoTooLarge, undo: false);
            }
            else
            {
                var text = await TryProviderAsync(provider, new StreamContent(audio), "memo.m4a", SpeechProvider.Mp4ContentType, language, vocabulary).ConfigureAwait(true);
                if (text is not null)
                {
                    return text;
                }
            }
        }

        if (pcm is null || !SpeechReady || SpeechModel is not { } model || SpeechModels.PathOf(model.Id) is not { } path)
        {
            return null;
        }

        var engine = Engine;
        return await Task.Run(() =>
        {
            var pieces = new List<string>();
            foreach (var slice in VoiceSlices(pcm))
            {
                var text = engine.Transcribe(slice, model.Id, path, language, vocabulary).Text.Trim();
                if (text.Length > 0)
                {
                    pieces.Add(text);
                }
            }

            return string.Join(' ', pieces);
        }).ConfigureAwait(true);
    }

    private static IEnumerable<float[]> VoiceSlices(FileStream pcm)
    {
        var sliceSamples = VoiceSliceSeconds * SpeechEngine.SampleRate;
        var searchSamples = VoiceQuietSearchSeconds * SpeechEngine.SampleRate;
        var windowSamples = VoiceQuietWindowMilliseconds * SpeechEngine.SampleRate / 1000;
        var buffer = new short[sliceSamples];
        pcm.Position = 0;
        while (pcm.Position < pcm.Length)
        {
            var bytes = MemoryMarshal.AsBytes(buffer.AsSpan());
            var count = pcm.ReadAtLeast(bytes, bytes.Length, throwIfEndOfStream: false) / sizeof(short);
            var end = count;
            if (pcm.Position < pcm.Length)
            {
                end = QuietestPoint(buffer, count - searchSamples, count, windowSamples);
                pcm.Position -= (count - end) * sizeof(short);
            }

            if (end >= SpeechEngine.MinimumSamples)
            {
                yield return PcmToFloats(buffer, end);
            }
        }
    }

    private static int QuietestPoint(short[] pcm, int from, int to, int window)
    {
        var quietest = to;
        var quietestEnergy = double.MaxValue;
        for (var offset = from; offset + window <= to; offset += window / 2)
        {
            double energy = 0;
            for (var index = offset; index < offset + window; index++)
            {
                energy += (double)pcm[index] * pcm[index];
            }

            if (energy < quietestEnergy)
            {
                quietestEnergy = energy;
                quietest = offset + (window / 2);
            }
        }

        return quietest;
    }

    private static float[] PcmToFloats(short[] pcm, int count)
    {
        var samples = new float[count];
        for (var index = 0; index < samples.Length; index++)
        {
            samples[index] = pcm[index] / PcmShortScale;
        }

        return samples;
    }
}

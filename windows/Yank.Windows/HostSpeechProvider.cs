// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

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
    private const int VoiceSliceSeconds = 50;
    private const int VoiceQuietSearchSeconds = 4;
    private const int VoiceQuietWindowMilliseconds = 200;
    private const float PcmShortScale = 32768f;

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
        var trimmed = address.Trim();
        if (trimmed.Length == 0)
        {
            Database.DeleteSetting(KeyProviderAddress);
            Database.DeleteSetting(KeyProviderModel);
            Database.DeleteSetting(KeyProviderKey);
            Changed?.Invoke();
            return null;
        }

        if (SpeechProvider.ParseAddress(trimmed) is null)
        {
            return BadProviderAddress;
        }

        var secret = key.Trim();
        if (!SpeechProvider.IsValidKey(secret))
        {
            return BadProviderKey;
        }

        if (secret.Length > 0)
        {
            try
            {
                Database.SetSetting(KeyProviderKey, Secrets.Protect(Encoding.UTF8.GetBytes(secret)));
            }
            catch (InvalidOperationException ex)
            {
                Log.Write("SpeechProvider", ex);
                return KeyNotKept;
            }
        }

        Database.SetSetting(KeyProviderAddress, trimmed);
        if (model.Trim().Length == 0)
        {
            Database.DeleteSetting(KeyProviderModel);
        }
        else
        {
            Database.SetSetting(KeyProviderModel, model.Trim());
        }

        Interlocked.Exchange(ref _providerFallbackNoted, 0);
        Changed?.Invoke();
        return null;
    }

    private SpeechProviderSettings? ProviderForSpeech()
    {
        if (!UseProviderSpeech || SpeechProvider.ParseAddress(ProviderAddress) is not { } address)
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

    private async Task<string?> TryProviderAsync(SpeechProviderSettings provider, byte[] audio, string fileName, string contentType, string? language, IReadOnlyList<VocabularyTerm> vocabulary)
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
            var text = await TryProviderAsync(provider, SpeechProvider.EncodeWav(pcm), "speech.wav", SpeechProvider.WavContentType, language, vocabulary).ConfigureAwait(true);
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
        var language = SpokenLanguage();
        var vocabulary = Synced.Vocabulary;
        if (pcm.Length >= SpeechEngine.MinimumSamples && ProviderForSpeech() is { } provider)
        {
            var text = await TryProviderAsync(provider, SpeechProvider.EncodeWav(pcm), "speech.wav", SpeechProvider.WavContentType, language, vocabulary).ConfigureAwait(false);
            if (text is not null)
            {
                if (tellSpeakers)
                {
                    Engine.FollowSpeakers(pcm);
                }

                var endMs = startMs + ((long)pcm.Length * 1000 / SpeechEngine.SampleRate);
                return text.Length == 0 ? [] : [new SpokenSegment(null, startMs, endMs, text)];
            }
        }

        var model = SpeechModel ?? throw new SpeechException("Add a speech model in Settings to record a meeting.");
        var path = SpeechModels.PathOf(model.Id) ?? throw new SpeechException("Add a speech model in Settings to record a meeting.");
        return await Task.Run(() => Engine.TranscribeChunk(pcm, startMs, model.Id, path, language, vocabulary, tellSpeakers)).ConfigureAwait(false);
    }

    private async Task<string?> TranscribeMemoAsync(string audioPath, short[]? pcm)
    {
        var language = SpokenLanguage();
        var vocabulary = Synced.Vocabulary;
        if (ProviderForSpeech() is { } provider)
        {
            var audio = await File.ReadAllBytesAsync(audioPath).ConfigureAwait(true);
            var text = await TryProviderAsync(provider, audio, "memo.m4a", SpeechProvider.Mp4ContentType, language, vocabulary).ConfigureAwait(true);
            if (text is not null)
            {
                return text;
            }
        }

        if (pcm is null || !SpeechReady || SpeechModel is not { } model || SpeechModels.PathOf(model.Id) is not { } path)
        {
            return null;
        }

        var pieces = new List<string>();
        foreach (var slice in VoiceSlices(pcm))
        {
            var spoken = await Task.Run(() => Engine.Transcribe(slice, model.Id, path, language, vocabulary)).ConfigureAwait(true);
            if (spoken.Text.Trim().Length > 0)
            {
                pieces.Add(spoken.Text.Trim());
            }
        }

        return string.Join(' ', pieces);
    }

    private static IEnumerable<float[]> VoiceSlices(short[] pcm)
    {
        var sliceSamples = VoiceSliceSeconds * SpeechEngine.SampleRate;
        var searchSamples = VoiceQuietSearchSeconds * SpeechEngine.SampleRate;
        var windowSamples = VoiceQuietWindowMilliseconds * SpeechEngine.SampleRate / 1000;
        var start = 0;
        while (start < pcm.Length)
        {
            var end = Math.Min(pcm.Length, start + sliceSamples);
            if (end < pcm.Length)
            {
                end = QuietestPoint(pcm, end - searchSamples, end, windowSamples);
            }

            if (end - start >= SpeechEngine.MinimumSamples)
            {
                yield return PcmToFloats(pcm, start, end);
            }

            start = end;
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

    private static float[] PcmToFloats(short[] pcm, int start, int end)
    {
        var samples = new float[end - start];
        for (var index = 0; index < samples.Length; index++)
        {
            samples[index] = pcm[start + index] / PcmShortScale;
        }

        return samples;
    }
}

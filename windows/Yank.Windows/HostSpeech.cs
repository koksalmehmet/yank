// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Windows;

/// <summary>The speech models and the settings that shape what dictation and meetings write.</summary>
internal sealed partial class Host
{
    private const int PercentOfWhole = 100;

    private SpeechModelStore? _speechModels;
    private SpeechEngine? _speechEngine;
    private bool? _engineFound;
    private CancellationTokenSource? _downloadCancel;

    /// <summary>The model being downloaded, or empty.</summary>
    public string SpeechDownloadId { get; private set; } = "";

    public int SpeechDownloadPercent { get; private set; }

    /// <summary>What went wrong with the last download or recording, or empty.</summary>
    public string SpeechError { get; private set; } = "";

    public SpeechModelStore SpeechModels => _speechModels ??= new SpeechModelStore(Database.SpeechDirectory);

    /// <summary>Whether the speech engine's library is installed next to Yank.</summary>
    public bool SpeechEngineFound => _engineFound ??= SpeechEngine.IsPresent();

    private SpeechEngine Engine => _speechEngine ??= new SpeechEngine(() => SpeechModels.DetectorPath());

    public IReadOnlyList<SpeechModelEntry> SpeechChoices => SpeechCatalogue.Current.Transcribers;

    /// <summary>The model that writes speech down: the one the person chose, or the default.</summary>
    public SpeechModelEntry? SpeechModel
    {
        get
        {
            var catalogue = SpeechCatalogue.Current;
            var chosen = Synced.SpeechModel is { } id ? catalogue.Find(id) : null;
            return chosen is { SeparatesSpeakers: false } ? chosen : catalogue.Find(catalogue.DefaultModel);
        }
    }

    /// <summary>The model that tells speakers apart in meetings.</summary>
    public SpeechModelEntry? SpeakerModel => SpeechCatalogue.Current.Find(SpeechCatalogue.Current.DefaultSpeakerModel);

    /// <summary>Whether the chosen model and the engine are both here, so Yank can write speech down.</summary>
    public bool SpeechReady => SpeechEngineFound && SpeechModel is { } model && SpeechModels.IsInstalled(model);

    public string SpeechLanguage => Synced.SpeechLanguage;

    public string VocabularyText => SyncedSettings.FormatVocabulary(Synced.Vocabulary);

    public string ReplacementsText => SyncedSettings.FormatReplacements(Synced.Replacements);

    public string AppStylesText => SyncedSettings.FormatAppStyles(Synced.AppStyles);

    public void ChooseSpeechModel(string id)
    {
        Synced.SetSpeechModel(id, NowMillis());
        AfterLocalChange();
    }

    public void SetSpeechLanguage(string language)
    {
        Synced.SetSpeechLanguage(language, NowMillis());
        AfterLocalChange();
    }

    /// <summary>Saves the vocabulary the person typed. Returns what is wrong with it, or null when it was saved.</summary>
    public string? SaveVocabulary(string text)
    {
        if (!SyncedSettings.TryParseVocabulary(text, out var terms, out var error))
        {
            return error;
        }

        Synced.SetVocabulary(terms, NowMillis());
        AfterLocalChange();
        return null;
    }

    public string? SaveReplacements(string text)
    {
        if (!SyncedSettings.TryParseReplacements(text, out var replacements, out var error))
        {
            return error;
        }

        Synced.SetReplacements(replacements, NowMillis());
        AfterLocalChange();
        return null;
    }

    public string? SaveAppStyles(string text)
    {
        if (!SyncedSettings.TryParseAppStyles(text, Synced.AppStyles, out var styles, out var error))
        {
            return error;
        }

        Synced.SetAppStyles(styles, NowMillis());
        AfterLocalChange();
        return null;
    }

    public void DownloadSpeechModel(SpeechModelEntry entry)
    {
        if (SpeechDownloadId.Length > 0)
        {
            return;
        }

        _downloadCancel = new CancellationTokenSource();
        SpeechDownloadId = entry.Id;
        SpeechDownloadPercent = Percent(SpeechModels.PartialBytes(entry), entry.Bytes);
        SpeechError = "";
        Changed?.Invoke();
        _ = DownloadSpeechModelAsync(entry, _downloadCancel.Token);
    }

    public void CancelSpeechDownload() => _downloadCancel?.Cancel();

    public void RemoveSpeechModel(SpeechModelEntry entry) => _ = RemoveSpeechModelAsync(entry);

    /// <summary>Letting go of the engine waits for a transcription that is running, so it is done off the window's thread.</summary>
    private async Task RemoveSpeechModelAsync(SpeechModelEntry entry)
    {
        try
        {
            await Task.Run(() =>
            {
                Engine.Unload();
                SpeechModels.Remove(entry);
            });
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Log.Write("Speech", ex);
            SpeechError = "Yank couldn’t remove the model.";
        }

        Changed?.Invoke();
    }

    private async Task DownloadSpeechModelAsync(SpeechModelEntry entry, CancellationToken cancellationToken)
    {
        var progress = new Progress<long>(bytes => _queue.TryEnqueue(() =>
        {
            var percent = Percent(bytes, entry.Bytes);
            if (percent != SpeechDownloadPercent && SpeechDownloadId == entry.Id)
            {
                SpeechDownloadPercent = percent;
                Changed?.Invoke();
            }
        }));
        try
        {
            await SpeechModels.DownloadAsync(entry, progress, cancellationToken);
            ShowHud("The speech model is ready.", undo: false);
        }
        catch (OperationCanceledException)
        {
            SpeechError = "";
        }
        catch (SpeechModelException ex)
        {
            Log.Write("Speech", ex);
            SpeechError = ex.Message;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException)
        {
            Log.Write("Speech", ex);
            SpeechError = "Yank couldn’t save the model.";
        }
        finally
        {
            SpeechDownloadId = "";
            _downloadCancel?.Dispose();
            _downloadCancel = null;
            Changed?.Invoke();
        }
    }

    private static int Percent(long bytes, long total) => total <= 0 ? 0 : (int)Math.Min(PercentOfWhole, bytes * PercentOfWhole / total);
}

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;

namespace Yank.Windows;

/// <summary>
/// Dictation: tap the Yank key to open the panel, hold it to talk. What was said is written down on this computer, cleaned up by rule,
/// kept as a text clip and pasted where the person was typing.
/// </summary>
internal sealed partial class Host
{
    private const int HoldMilliseconds = 300;
    private const int MaxDictationSeconds = 120;
    private const string DictationSource = "Dictation";
    private const string ReleaseToInsert = "Release to insert";
    private const string RunAgainToInsert = "Run Dictate again to insert";
    private const string EscCancels = " · esc cancels";

    /// <summary>Speech is quiet next to a full-scale signal: its loudness is multiplied by this so the bars of the level move.</summary>
    private const float VoiceLevelGain = 8f;

    private readonly List<float> _dictated = [];
    private readonly object _dictatedGate = new();
    private KeyReleaseWatcher? _holdWatcher;
    private DispatcherTimer? _holdTimer;
    private AudioCapture? _dictation;
    private KeyReleaseWatcher? _cancelWatcher;
    private bool _holding;
    private bool _holdSpent;
    private bool _dictating;
    private bool _dictationStarting;
    private bool _dictationStopAsked;
    private bool _dictationCapped;
    private string _lastDictation = "";

    /// <summary>Called when the Yank key goes down. Returns true when dictation took the key, which then decides between tap and hold.</summary>
    private bool BeginHold()
    {
        if (!SpeechReady)
        {
            return false;
        }

        if (_holding)
        {
            return true;
        }

        RememberForeground();
        try
        {
            _holdWatcher = new KeyReleaseWatcher(PanelKey.Key, () => _queue.TryEnqueue(EndHold));
        }
        catch (InvalidOperationException ex)
        {
            Log.Write("Hold", ex);
            return false;
        }

        _holding = true;
        _holdSpent = false;
        _holdTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(HoldMilliseconds) };
        _holdTimer.Tick += (_, _) =>
        {
            _holdTimer?.Stop();
            _holdSpent = true;
            if (!Native.IsKeyDown(PanelKey.Key))
            {
                // The key went up unseen, as it does while an elevated window has the focus, so the hold is over.
                EndHold();
                return;
            }

            _ = StartDictationAsync();
        };
        _holdTimer.Start();
        if (!Native.IsKeyDown(PanelKey.Key))
        {
            EndHold();
        }

        return true;
    }

    /// <summary>The Yank key went up: a short tap opens the panel, and a hold that was talking now gets written down.</summary>
    private void EndHold()
    {
        if (!_holding)
        {
            return;
        }

        _holding = false;
        _holdTimer?.Stop();
        _holdTimer = null;
        _holdWatcher?.Dispose();
        _holdWatcher = null;
        if (_dictating)
        {
            FinishDictation();
        }
        else if (_dictationStarting)
        {
            _dictationStopAsked = true;
        }
        else if (!_holdSpent)
        {
            TogglePanel();
        }
    }

    /// <summary>Stops listening and lets go of the speech engine when Yank quits.</summary>
    private void EndSpeech()
    {
        _holdTimer?.Stop();
        _holdWatcher?.Dispose();
        _holdWatcher = null;
        StopListening();
        _downloadCancel?.Cancel();
        _meeting?.Dispose();
        _meeting = null;
        _meetingLive?.Close();
        _speechEngine?.Dispose();
    }

    private void TogglePanel()
    {
        if (_panel.IsOpen)
        {
            _panel.Hide();
        }
        else
        {
            ShowPanel();
        }
    }

    /// <summary>The "dictate" command: starts listening, and a second run stops and writes it down.</summary>
    private void ToggleDictation()
    {
        if (_dictating)
        {
            FinishDictation();
            return;
        }

        if (_dictationStarting)
        {
            _dictationStopAsked = true;
            return;
        }

        if (!SpeechReady)
        {
            ShowSettingsOnVoice();
            return;
        }

        RememberForeground();
        HidePanels();
        _ = StartDictationAsync();
    }

    private void ShowSettingsOnVoice()
    {
        HidePanels();
        if (WelcomePending)
        {
            _yank.ShowWelcome();
            return;
        }

        Lock.CheckIdleExpiry();
        _yank.ShowVoiceSettings();
    }

    /// <summary>
    /// Starts listening. Reaching the microphone can take seconds, so the window does not wait for it. A stop asked for meanwhile, by
    /// letting go of the key or running the command again, is carried out as soon as listening has begun.
    /// </summary>
    private async Task StartDictationAsync()
    {
        if (_dictating || _dictationStarting)
        {
            return;
        }

        lock (_dictatedGate)
        {
            _dictated.Clear();
        }

        _dictationCapped = false;
        _dictationStopAsked = false;
        _dictationStarting = true;
        var capture = new AudioCapture(loopback: false);
        capture.Samples += OnDictationSamples;
        try
        {
            await Task.Run(() => capture.Start());
        }
        catch (SpeechException ex)
        {
            _holdSpent = true;
            ShowHud(ex.Message, undo: false);
            return;
        }
        finally
        {
            _dictationStarting = false;
        }

        _dictation = capture;
        _dictating = true;
        if (_dictationStopAsked)
        {
            FinishDictation();
            return;
        }

        _hud.ShowListening((_holding ? ReleaseToInsert : RunAgainToInsert) + (WatchForCancel() ? EscCancels : ""));
    }

    /// <summary>Watches for Escape while listening, so it can cancel. Returns false when the keyboard cannot be watched.</summary>
    private bool WatchForCancel()
    {
        try
        {
            _cancelWatcher = new KeyReleaseWatcher((uint)Native.VkEscape, () => _queue.TryEnqueue(CancelDictation));
            return true;
        }
        catch (InvalidOperationException ex)
        {
            Log.Write("Dictation", ex);
            return false;
        }
    }

    /// <summary>Lets go of the microphone and of the Escape watch.</summary>
    private void StopListening()
    {
        _dictation?.Dispose();
        _dictation = null;
        _cancelWatcher?.Dispose();
        _cancelWatcher = null;
    }

    /// <summary>Escape while listening: throws away what was said, writes nothing and pastes nothing.</summary>
    private void CancelDictation()
    {
        if (!_dictating)
        {
            return;
        }

        _dictating = false;
        StopListening();
        lock (_dictatedGate)
        {
            _dictated.Clear();
        }

        _hud.Hide();
    }

    /// <summary>Runs on the capture thread.</summary>
    private void OnDictationSamples(float[] samples)
    {
        var level = Math.Min(1f, VoiceLevel(samples) * VoiceLevelGain);
        _queue.TryEnqueue(() => _hud.PushLevel(level));
        var full = false;
        lock (_dictatedGate)
        {
            _dictated.AddRange(samples);
            full = _dictated.Count >= MaxDictationSeconds * SpeechEngine.SampleRate;
        }

        if (full && !_dictationCapped)
        {
            _dictationCapped = true;
            _queue.TryEnqueue(() =>
            {
                if (_holding)
                {
                    EndHold();
                }
                else
                {
                    FinishDictation();
                }
            });
        }
    }

    /// <summary>The loudness of a stretch of samples: the root of their mean square.</summary>
    private static float VoiceLevel(float[] samples)
    {
        if (samples.Length == 0)
        {
            return 0;
        }

        double sum = 0;
        foreach (var sample in samples)
        {
            sum += sample * sample;
        }

        return (float)Math.Sqrt(sum / samples.Length);
    }

    private void FinishDictation()
    {
        if (!_dictating)
        {
            return;
        }

        _dictating = false;
        StopListening();
        float[] pcm;
        lock (_dictatedGate)
        {
            pcm = _dictated.ToArray();
            _dictated.Clear();
        }

        if (pcm.Length < SpeechEngine.MinimumSamples)
        {
            ShowHud("Nothing was said.", undo: false);
            return;
        }

        _hud.ShowStatus("Writing it down…");
        _ = WriteDownAsync(pcm, Path.GetFileName(Native.ExecutableOf(_pasteTarget)));
    }

    private async Task WriteDownAsync(float[] pcm, string program)
    {
        try
        {
            var model = SpeechModel ?? throw new SpeechException("Add a speech model in Settings to dictate.");
            var path = SpeechModels.PathOf(model.Id) ?? throw new SpeechException("Add a speech model in Settings to dictate.");
            var language = Synced.SpeechLanguage;
            var vocabulary = Synced.Vocabulary;
            var spoken = await Task.Run(() => Engine.Transcribe(pcm, model.Id, path, language == SyncedSettings.AutoLanguage ? null : language, vocabulary));
            var style = Synced.AppStyles.FirstOrDefault(entry => entry.IsWindows && SameProgram(entry.App, program))?.Style;
            var text = SpokenCleanup.Clean(spoken.Text, Synced.Replacements, style, SpeaksEnglish(model, language));
            if (text.Length == 0)
            {
                ShowHud("Nothing was said.", undo: false);
                return;
            }

            _lastDictation = text;
            StoreText(DictationSource, text);
            _hud.Hide();
            PasteText(text);
        }
        catch (SpeechException ex)
        {
            Log.Write("Dictation", ex);
            ShowHud(ex.Message, undo: false);
        }
        catch (Exception ex) when (ex is DllNotFoundException or BadImageFormatException or EntryPointNotFoundException or InvalidOperationException)
        {
            Log.Write("Dictation", ex);
            ShowHud("Yank couldn’t start its speech engine.", undo: false);
        }
    }

    private void PasteLastDictation()
    {
        if (_lastDictation.Length == 0)
        {
            ShowHud("Nothing has been dictated yet.", undo: false);
            return;
        }

        RememberForeground();
        PasteText(_lastDictation);
    }

    private static bool SameProgram(string style, string program) =>
        string.Equals(Path.GetFileNameWithoutExtension(style), Path.GetFileNameWithoutExtension(program), StringComparison.OrdinalIgnoreCase);

    /// <summary>Spoken punctuation and fillers are cleaned only for English, which is what the rules know.</summary>
    private static bool SpeaksEnglish(SpeechModelEntry model, string language) =>
        language == SpokenCleanup.EnglishLanguage
        || (language == SyncedSettings.AutoLanguage && model.Languages is { Count: 1 } only && only[0] == SpokenCleanup.EnglishLanguage);
}

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;

namespace Yank.Windows;

/// <summary>The Voice group of the General page: the speech model, the language and the words dictation should know.</summary>
internal sealed partial class YankWindow
{
    private const double ListBoxHeight = 112;
    private const double ModelBoxWidth = 260;
    private const double MegabyteBytes = 1024d * 1024d;
    private const string AutomaticLanguageLabel = "Detect it";
    private const string VoiceAnchor = "voice";

    private static readonly string[] CommonLanguages = ["en", "es", "fr", "de", "it", "pt", "nl", "pl", "ru", "tr", "ar", "hi", "ja", "ko", "zh"];

    /// <summary>Opens Settings on the General page, at the Voice group.</summary>
    public void ShowVoiceSettings() => ShowAt(Place.General, VoiceAnchor);

    private StackPanel VoiceGroup()
    {
        var group = Anchored(VoiceAnchor, Group("Voice"));
        var rows = new List<UIElement>();
        if (!_host.SpeechEngineFound)
        {
            rows.Add(Row("Speech engine", Widgets.Text("Not found", TypeScale.Body, secondary: true)));
        }

        if (FirstUseModel() is { } firstUse)
        {
            var intro = Widgets.Text("Dictation works offline. It needs " + firstUse.Name + ", one download of " + SizeLabel(firstUse.Bytes) + ".", TypeScale.Body, secondary: true);
            intro.TextWrapping = TextWrapping.Wrap;
            intro.Margin = new Thickness(Space.Xxl, Space.Lg, Space.Xxl, Space.Lg);
            rows.Add(Ruled(intro));
        }

        rows.Add(ModelRow());
        rows.Add(ModelActionRow());
        if (_host.SpeechError.Length > 0)
        {
            rows.Add(Row("Problem", Widgets.Text(_host.SpeechError, TypeScale.Body, secondary: true)));
        }

        rows.Add(LanguageRow());
        rows.Add(SpeakerModelRow());
        if (_host.HasAccount)
        {
            rows.Add(ToggleRow("Let my phones type here", _host.PhonesMayType, _host.SetPhonesMayType));
        }

        rows.Add(ToggleRow("Use my provider for speech", _host.ProviderSwitchOn, _host.SetUseProviderSpeech));

        rows.Add(ToggleRow("Offer to record calls", _host.OfferCalls, _host.SetOfferCalls));

        group.Children.Add(Form(rows));
        if (_host.ProviderSwitchOn)
        {
            group.Children.Add(ProviderEditor());
        }
        group.Children.Add(WordsEditor("Vocabulary", "A term per line. Add the ways it gets misspelled after a colon: Yank: yank, yanc", _host.VocabularyText, _host.SaveVocabulary));
        group.Children.Add(WordsEditor("Replacements", "What was heard, then an arrow, then what to write: dee dee -> DD", _host.ReplacementsText, _host.SaveReplacements));
        group.Children.Add(WordsEditor("Writing styles", "A program per line with formal, casual, concise or verbatim: slack.exe: casual", _host.AppStylesText, _host.SaveAppStyles));
        return group;
    }

    private UIElement ProviderEditor()
    {
        var heading = Widgets.Text("Speech provider", TypeScale.Body, strong: true);
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level3);
        var hint = Widgets.Text(
            _host.ProviderConfigured
                ? "Dictation, meetings and voice memos go to " + _host.ProviderHost + " while the switch above is on."
                : "Your own OpenAI-compatible service. Until you add its address, speech stays on this PC.",
            TypeScale.Small,
            secondary: true);
        hint.TextWrapping = TextWrapping.Wrap;
        var address = Field("Provider address");
        address.Text = _host.ProviderAddress;
        var model = Field("Speech model name, " + SpeechProvider.DefaultModel + " if empty");
        model.Text = _host.ProviderModelEntry;
        var key = new PasswordBox
        {
            PlaceholderText = _host.ProviderKeyKept ? "API key kept on this PC" : "API key",
            FontFamily = Theme.Sans,
            FontSize = TypeScale.Body,
            Height = Metrics.ButtonHeight,
            Background = Theme.Card,
            BorderBrush = Theme.ControlBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(Radius.Field),
        };
        AutomationProperties.SetName(key, "API key");
        var problem = Widgets.Text("", TypeScale.Small, secondary: true);
        problem.TextWrapping = TextWrapping.Wrap;
        problem.Visibility = Visibility.Collapsed;
        var savedAddress = address.Text;
        var savedModel = model.Text;
        void ShowProblem(string? error)
        {
            problem.Text = error ?? "";
            problem.Visibility = error is null ? Visibility.Collapsed : Visibility.Visible;
        }

        bool SaveEdit()
        {
            if (address.Text.Trim() == savedAddress.Trim() && model.Text.Trim() == savedModel.Trim() && key.Password.Length == 0)
            {
                ShowProblem(null);
                return true;
            }

            var error = _host.SaveSpeechProvider(address.Text, model.Text, key.Password);
            if (error is null)
            {
                savedAddress = address.Text;
                savedModel = model.Text;
                key.Password = "";
            }

            ShowProblem(error);
            return error is null;
        }

        _pendingEdits.Add(new WordsEdit(SaveEdit, address, problem));
        foreach (var control in new FrameworkElement[] { address, model, key })
        {
            control.GotFocus += (_, _) => _editingWords = true;
            control.LostFocus += (_, _) => _editingWords = false;
        }

        var save = Widgets.Quiet("Save");
        AutomationProperties.SetName(save, "Save speech provider");
        save.HorizontalAlignment = HorizontalAlignment.Right;
        save.Click += (_, _) =>
        {
            SaveEdit();
            _window.DispatcherQueue.TryEnqueue(OnHostChanged);
        };
        var stack = new StackPanel { Spacing = Space.Md };
        stack.Children.Add(heading);
        stack.Children.Add(hint);
        stack.Children.Add(address);
        stack.Children.Add(model);
        stack.Children.Add(key);
        stack.Children.Add(problem);
        stack.Children.Add(save);
        return stack;
    }

    /// <summary>A word list waiting to be saved, with the box it is typed in and the line that shows what is wrong with it.</summary>
    private sealed record WordsEdit(Func<bool> Save, TextBox Box, TextBlock Problem);

    private string SpeechPercentText() => _host.SpeechDownloadPercent.ToString(CultureInfo.InvariantCulture) + "%";

    private static string SizeLabel(long bytes) => (bytes / MegabyteBytes).ToString("0", CultureInfo.InvariantCulture) + " MB";

    private UIElement ModelRow()
    {
        var choices = _host.SpeechChoices;
        var chosen = _host.SpeechModel;
        var box = Widgets.Select(new ComboBox { Width = ModelBoxWidth, SelectedIndex = chosen is null ? -1 : choices.ToList().FindIndex(model => model.Id == chosen.Id) });
        AutomationProperties.SetName(box, "Speech model");
        foreach (var model in choices)
        {
            box.Items.Add(model.Name + " · " + SizeLabel(model.Bytes));
        }

        box.SelectionChanged += (_, _) =>
        {
            if (!_filling && box.SelectedIndex >= 0 && box.SelectedIndex < choices.Count && choices[box.SelectedIndex].Id != chosen?.Id)
            {
                _host.ChooseSpeechModel(choices[box.SelectedIndex].Id);
            }
        };
        return Row("Speech model", box);
    }

    private SpeechModelEntry? FirstUseModel() =>
        _host.SpeechEngineFound && _host.SpeechModel is { } model && !_host.SpeechModels.IsInstalled(model) ? model : null;

    /// <summary>Download, stop or remove, for the chosen model.</summary>
    private UIElement ModelActionRow()
    {
        var model = _host.SpeechModel;
        if (model is null)
        {
            return Row("Model", Widgets.Text("None", TypeScale.Body, secondary: true));
        }

        return ModelStateRow("Model", model);
    }

    private UIElement ModelStateRow(string title, SpeechModelEntry model)
    {
        if (_host.SpeechDownloadId == model.Id)
        {
            var stop = Widgets.Quiet("Stop");
            AutomationProperties.SetName(stop, "Stop downloading " + model.Name);
            stop.Click += (_, _) => _host.CancelSpeechDownload();
            var control = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg };
            _speechPercentBlock = Widgets.Text(SpeechPercentText(), TypeScale.Body, secondary: true);
            control.Children.Add(_speechPercentBlock);
            control.Children.Add(stop);
            return Row(title, control);
        }

        if (_host.SpeechModels.IsInstalled(model))
        {
            var remove = Widgets.Quiet("Remove");
            AutomationProperties.SetName(remove, "Remove " + model.Name);
            remove.Click += (_, _) => _host.RemoveSpeechModel(model);
            var control = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg };
            control.Children.Add(Widgets.Text("On this PC", TypeScale.Body, secondary: true));
            control.Children.Add(remove);
            return Row(title, control);
        }

        var download = Widgets.Quiet((_host.SpeechModels.PartialBytes(model) > 0 ? "Carry on" : "Download") + " · " + SizeLabel(model.Bytes));
        AutomationProperties.SetName(download, "Download " + model.Name);
        download.IsEnabled = _host.SpeechDownloadId.Length == 0;
        download.Click += (_, _) => _host.DownloadSpeechModel(model);
        return Row(title, download);
    }

    private UIElement SpeakerModelRow()
    {
        var model = _host.SpeakerModel;
        return model is null ? Row("Speaker labels", Widgets.Text("None", TypeScale.Body, secondary: true)) : ModelStateRow("Speaker labels", model);
    }

    private UIElement LanguageRow()
    {
        var model = _host.SpeechModel;
        var codes = new List<string> { SyncedSettings.AutoLanguage };
        codes.AddRange(model?.Languages ?? CommonLanguages);
        if (!codes.Contains(_host.SpeechLanguage))
        {
            codes.Add(_host.SpeechLanguage);
        }

        var box = Widgets.Select(new ComboBox { Width = ControlWidth, SelectedIndex = codes.IndexOf(_host.SpeechLanguage) });
        AutomationProperties.SetName(box, "Language");
        foreach (var code in codes)
        {
            box.Items.Add(LanguageName(code));
        }

        box.SelectionChanged += (_, _) =>
        {
            if (!_filling && box.SelectedIndex >= 0 && box.SelectedIndex < codes.Count && codes[box.SelectedIndex] != _host.SpeechLanguage)
            {
                _host.SetSpeechLanguage(codes[box.SelectedIndex]);
            }
        };
        return Row("Language", box);
    }

    private static string LanguageName(string code)
    {
        if (code == SyncedSettings.AutoLanguage)
        {
            return AutomaticLanguageLabel;
        }

        try
        {
            var name = CultureInfo.GetCultureInfo(code).NativeName;
            return name.Length == 0 ? code : name;
        }
        catch (CultureNotFoundException)
        {
            return code;
        }
    }

    /// <summary>A heading, a hint, and a box of lines that is saved when the person leaves it, closes the window or goes to another page. A line Yank cannot use shows what is wrong.</summary>
    private UIElement WordsEditor(string title, string hint, string text, Func<string, string?> save)
    {
        var heading = Widgets.Text(title, TypeScale.Body, strong: true);
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level3);
        var box = new TextBox
        {
            Text = text,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.NoWrap,
            FontFamily = Theme.Sans,
            FontSize = TypeScale.Body,
            Height = ListBoxHeight,
            PlaceholderText = hint,
        };
        Widgets.Boxed(box);
        ScrollViewer.SetVerticalScrollBarVisibility(box, ScrollBarVisibility.Auto);
        AutomationProperties.SetName(box, title);
        var problem = Widgets.Text("", TypeScale.Small, secondary: true);
        problem.TextWrapping = TextWrapping.Wrap;
        problem.Visibility = Visibility.Collapsed;
        var saved = text;
        void ShowProblem(string? error)
        {
            problem.Text = error ?? "";
            problem.Visibility = error is null ? Visibility.Collapsed : Visibility.Visible;
        }

        bool SaveEdit()
        {
            if (box.Text.Trim() == saved.Trim())
            {
                ShowProblem(null);
                return true;
            }

            var attempt = box.Text;
            var before = saved;
            saved = attempt;
            var error = save(attempt);
            if (error is not null)
            {
                saved = before;
            }

            ShowProblem(error);
            return error is null;
        }

        _pendingEdits.Add(new WordsEdit(SaveEdit, box, problem));
        box.TextChanged += (_, _) =>
        {
            if (problem.Visibility == Visibility.Visible)
            {
                SaveEdit();
            }
        };
        box.GotFocus += (_, _) => _editingWords = true;
        box.LostFocus += (_, _) =>
        {
            SaveEdit();
            _editingWords = false;
            _window.DispatcherQueue.TryEnqueue(OnHostChanged);
        };
        var stack = new StackPanel { Spacing = Space.Md };
        stack.Children.Add(heading);
        stack.Children.Add(box);
        stack.Children.Add(problem);
        return stack;
    }
}

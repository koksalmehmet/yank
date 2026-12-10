// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Yank.Windows;

/// <summary>Writes a note inside the panel. It is saved while the person types, and a new note exists only once it has text.</summary>
internal sealed class NoteView
{
    private const int SaveDelayMilliseconds = 600;
    private const string FieldName = "Note";

    private readonly Host _host;
    private readonly TextBox _text = new();
    private readonly DispatcherTimer _delay = new() { Interval = TimeSpan.FromMilliseconds(SaveDelayMilliseconds) };
    private string? _id;
    private bool _changed;
    private string _loaded = "";

    public NoteView(Host host)
    {
        _host = host;
        _text.AcceptsReturn = true;
        _text.TextWrapping = TextWrapping.Wrap;
        _text.FontFamily = Theme.Sans;
        _text.FontSize = TypeScale.Body;
        _text.BorderThickness = new Thickness(0);
        _text.Background = Theme.Transparent;
        _text.Padding = new Thickness(Space.Xl);
        _text.UseSystemFocusVisuals = true;
        AutomationProperties.SetName(_text, FieldName);
        _text.TextChanged += (_, _) =>
        {
            if (_text.Text == _loaded)
            {
                return;
            }

            _changed = true;
            _delay.Stop();
            _delay.Start();
        };
        _delay.Tick += (_, _) => Flush();
    }

    /// <summary>The page for a note, or for an empty one when the id is null.</summary>
    public PanelPageContent Open(string? id, string text, string title)
    {
        Flush();
        _id = id;
        _text.Text = text;
        _loaded = _text.Text;
        _changed = false;
        _text.Select(_text.Text.Length, 0);
        return new PanelPageContent(title, _text) { Focus = _text, Left = Flush };
    }

    /// <summary>Saves what was typed since the last save. Run when the page closes and when Yank quits.</summary>
    public void Flush()
    {
        _delay.Stop();
        if (!_changed)
        {
            return;
        }

        _changed = false;
        if (_id is null && _text.Text.Trim().Length == 0)
        {
            return;
        }

        if (_host.SaveNote(_id, _text.Text) is { } saved)
        {
            _id = saved.Id;
            _loaded = _text.Text;
        }
    }
}

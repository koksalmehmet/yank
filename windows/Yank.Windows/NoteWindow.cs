// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.System;
using Yank.Core;

namespace Yank.Windows;

/// <summary>Writes a note. It is saved while the person types, and a new note exists only once it has text.</summary>
internal sealed class NoteWindow
{
    private const double NoteWidth = 520;
    private const double NoteHeight = 460;
    private const double TopFraction = 0.3;
    private const int SaveDelayMilliseconds = 600;
    private const string Untitled = "New note";
    private const string FieldName = "Note";

    private readonly Host _host;
    private readonly Window _window = new() { Title = Untitled };
    private readonly TextBox _text = new();
    private readonly DispatcherTimer _delay = new() { Interval = TimeSpan.FromMilliseconds(SaveDelayMilliseconds) };
    private string? _id;
    private bool _changed;
    private string _loaded = "";

    public NoteWindow(Host host)
    {
        _host = host;
        Chrome.Prepare(_window, WindowRole.Note);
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
        _text.PreviewKeyDown += (_, args) =>
        {
            if (args.Key == VirtualKey.Escape)
            {
                args.Handled = true;
                Hide();
            }
        };
        _delay.Tick += (_, _) => Flush();
        _window.Content = new Grid
        {
            Background = Theme.Canvas,
            RequestedTheme = Theme.Dark ? ElementTheme.Dark : ElementTheme.Light,
            Children = { _text },
        };
        _window.AppWindow.Closing += (_, args) =>
        {
            if (_host.Quitting)
            {
                Flush();
                return;
            }

            args.Cancel = true;
            Hide();
        };
    }

    public Window Window => _window;

    /// <summary>Opens a note, or an empty one when the id is null.</summary>
    public void Show(string? id, string text, string title)
    {
        Flush();
        _id = id;
        _text.Text = text;
        _loaded = _text.Text;
        _changed = false;
        _window.Title = title;
        Chrome.PlaceCentered(_window, NoteWidth, NoteHeight, TopFraction);
        _window.AppWindow.Show();
        _window.Activate();
        _text.Focus(FocusState.Programmatic);
        _text.Select(_text.Text.Length, 0);
    }

    /// <summary>Saves what was typed since the last save. Run when the window closes and when Yank quits.</summary>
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
            _window.Title = saved.DisplayName;
        }
    }

    private void Hide()
    {
        Flush();
        _window.AppWindow.Hide();
    }
}

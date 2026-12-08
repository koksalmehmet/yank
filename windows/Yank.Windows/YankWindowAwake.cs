// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.ComponentModel;
using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Yank.Windows;

/// <summary>The Keep awake page of the settings window.</summary>
internal sealed partial class YankWindow
{
    private const int PickerProgramLimit = 40;
    private const double ProgramPickerWidth = 240;

    /// <summary>The programs running when the page was opened, or null until they have been listed. Listing walks every process, so it runs once per visit, off the window thread.</summary>
    private IReadOnlyList<RunningProgram>? _awakePrograms;
    private bool _awakeListing;

    /// <summary>Opens Settings on the Keep awake page.</summary>
    public void ShowAwakeSettings()
    {
        _place = Place.Awake;
        _awakePrograms = null;
        _connecting = false;
        _arming = false;
        ShowSettings();
    }

    private async Task ListAwakeProgramsAsync()
    {
        _awakeListing = true;
        IReadOnlyList<RunningProgram> running;
        try
        {
            running = await Task.Run(() => Programs.Running());
        }
        catch (Exception ex) when (ex is Win32Exception or InvalidOperationException)
        {
            Log.Write("Programs", ex);
            running = [];
        }
        finally
        {
            _awakeListing = false;
        }

        if (_place == Place.Awake)
        {
            _awakePrograms = running;
            RefreshSettingsContent(activate: false);
        }
    }

    private StackPanel AwakePage()
    {
        if (_awakePrograms is null && !_awakeListing)
        {
            _ = ListAwakeProgramsAsync();
        }

        var page = new StackPanel { Spacing = Space.Xxxl };
        page.Children.Add(PageHeader("Keep awake"));

        var rows = new List<UIElement>();
        if (_host.AwakeStatus.Length > 0)
        {
            var stop = Widgets.Primary("Allow sleep");
            stop.Click += (_, _) => _host.Run("allowSleep");
            rows.Add(Row(_host.AwakeStatus, stop));
        }

        rows.Add(AgentsRow());
        rows.Add(ProgramRow());
        rows.Add(StartRow("For 1 hour", "awakeOneHour"));
        rows.Add(StartRow("Until turned off", "awakeIndefinitely"));
        page.Children.Add(Form(rows));

        var whileAwake = new StackPanel { Spacing = Space.Lg };
        var heading = Widgets.Text("While awake", TypeScale.Input, semibold: true);
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        whileAwake.Children.Add(heading);
        whileAwake.Children.Add(Form(new List<UIElement>
        {
            ToggleRow("Keep working with the lid closed, on power", _host.LidClosedWorks, _host.SetLidClosedWorks),
            ToggleRow("Tell my phone when it ends or stalls", _host.TellPhoneWhenAwakeEnds, _host.SetTellPhoneWhenAwakeEnds),
        }));
        page.Children.Add(whileAwake);
        return page;
    }

    private UIElement StartRow(string title, string commandId)
    {
        var start = Widgets.Quiet("Start");
        AutomationProperties.SetName(start, title);
        start.Click += (_, _) => _host.Run(commandId);
        return Row(title, start);
    }

    private UIElement AgentsRow()
    {
        var running = (_awakePrograms ?? []).Count(static program => Programs.AgentOf(program) is not null);
        var control = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg };
        control.Children.Add(Widgets.Text(
            running == 0 ? "None running" : running.ToString(CultureInfo.InvariantCulture) + " running",
            TypeScale.Input,
            secondary: true));
        var start = Widgets.Quiet("Start");
        AutomationProperties.SetName(start, "While an agent runs");
        start.IsEnabled = running > 0;
        start.Click += (_, _) => _host.Run("keepAwakeForAgents");
        control.Children.Add(start);
        return Row("While an agent runs", control);
    }

    private UIElement ProgramRow()
    {
        var programs = (_awakePrograms ?? [])
            .OrderByDescending(static program => program.Cpu)
            .Take(PickerProgramLimit)
            .ToArray();
        var box = new ComboBox { Width = ProgramPickerWidth, PlaceholderText = "Pick a program" };
        AutomationProperties.SetName(box, "Program to wait for");
        foreach (var program in programs)
        {
            var title = program.Title.Length > 0 ? " · " + program.Title : "";
            box.Items.Add(program.Name + " (" + program.Key.Id.ToString(CultureInfo.InvariantCulture) + ")" + title);
        }

        var start = Widgets.Quiet("Start");
        AutomationProperties.SetName(start, "Until a program ends");
        start.IsEnabled = false;
        box.SelectionChanged += (_, _) => start.IsEnabled = box.SelectedIndex >= 0;
        start.Click += (_, _) =>
        {
            if (box.SelectedIndex >= 0 && box.SelectedIndex < programs.Length)
            {
                _host.KeepAwakeUntilProgramEnds(programs[box.SelectedIndex]);
            }
        };

        var control = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg };
        control.Children.Add(box);
        control.Children.Add(start);
        return Row("Until a program ends", control);
    }
}

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.ComponentModel;
using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Yank.Windows;

/// <summary>The keep awake parts of the Commands page: the program picker and the "While awake" group.</summary>
internal sealed partial class YankWindow
{
    private const int PickerProgramLimit = 40;
    private const double ProgramPickerWidth = 240;
    private const string UntilProgramCommandId = "keepAwakeUntilCommandEnds";
    private const string ProgramAnchor = "program";

    /// <summary>The programs running when the page was opened, or null until they have been listed. Listing walks every process, so it runs once per visit, off the window thread.</summary>
    private IReadOnlyList<RunningProgram>? _awakePrograms;
    private bool _awakeListing;
    private StackPanel? _programControl;

    /// <summary>Opens Settings on the Commands page, at the row that waits for a program to end.</summary>
    public void ShowAwakeSettings()
    {
        _awakePrograms = null;
        ShowAt(Place.Commands, ProgramAnchor);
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

        if (_place == Place.Commands && _programControl is not null)
        {
            _awakePrograms = running;
            FillProgramControl(_programControl);
        }
    }

    private UIElement WhileAwakeGroup()
    {
        var group = Group("While awake");
        var rows = new List<UIElement>();
        if (_host.AwakeStatus.Length > 0)
        {
            var stop = Widgets.Primary("Allow sleep");
            stop.Click += (_, _) => _host.Run("allowSleep");
            rows.Add(Row(_host.AwakeStatus, stop));
        }

        rows.Add(ToggleRow("Keep working with the lid closed, on power", _host.LidClosedWorks, _host.SetLidClosedWorks));
        rows.Add(ToggleRow("Tell my iPhone when it ends or stalls", _host.TellPhoneWhenAwakeEnds, _host.SetTellPhoneWhenAwakeEnds));
        group.Children.Add(Form(rows));
        return group;
    }

    private UIElement ProgramRow(string title)
    {
        _programControl = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg };
        FillProgramControl(_programControl);
        return Row(title, _programControl);
    }

    private void FillProgramControl(StackPanel control)
    {
        var programs = (_awakePrograms ?? [])
            .OrderByDescending(static program => program.Cpu)
            .Take(PickerProgramLimit)
            .ToArray();
        var box = Widgets.Select(new ComboBox { Width = ProgramPickerWidth, PlaceholderText = "Pick a program" });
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

        control.Children.Clear();
        control.Children.Add(box);
        control.Children.Add(start);
    }
}

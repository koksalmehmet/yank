// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Yank.Windows;

/// <summary>The AI group at the top of the Commands page: which agent answers, and where the agents are.</summary>
internal sealed partial class YankWindow
{
    private const string NoAgentLabel = "Nothing";

    private StackPanel AiGroup()
    {
        var group = Group("AI");
        var rows = new List<UIElement> { AskWithRow() };
        foreach (var tool in AgentTool.All)
        {
            rows.Add(Row(tool.Title, Widgets.Text(_host.AgentFound(tool) ? "Found on this PC" : "Not found", TypeScale.Body, secondary: true)));
        }

        var look = Widgets.Quiet("Look again");
        look.Click += (_, _) => _host.LookForAgents();
        rows.Add(Row("Find your agents", look));
        rows.Add(HandOffFolderRow());
        group.Children.Add(Form(rows));
        return group;
    }

    private UIElement HandOffFolderRow()
    {
        var control = new StackPanel { Orientation = Orientation.Horizontal, Spacing = Space.Lg };
        var folder = _host.HandOffFolder;
        control.Children.Add(Widgets.Text(folder.Length == 0 ? "None" : Path.GetFileName(folder.TrimEnd(Path.DirectorySeparatorChar)), TypeScale.Body, secondary: true));
        var choose = Widgets.Quiet("Choose…");
        AutomationProperties.SetName(choose, "Folder for hand-offs");
        choose.Click += (_, _) => _host.ChooseHandOffFolder(Chrome.Handle(_window));
        control.Children.Add(choose);
        return Row("Folder for hand-offs", control);
    }

    private UIElement AskWithRow()
    {
        var found = AgentTool.All.Where(_host.AgentFound).ToList();
        var chosen = _host.ChosenAgent;
        if (chosen is not null && !found.Contains(chosen))
        {
            found.Add(chosen);
        }

        var box = Widgets.Select(new ComboBox { Width = ControlWidth, SelectedIndex = chosen is null ? 0 : found.IndexOf(chosen) + 1 });
        AutomationProperties.SetName(box, "Ask with");
        box.Items.Add(NoAgentLabel);
        foreach (var tool in found)
        {
            box.Items.Add(tool.Title);
        }

        box.SelectionChanged += (_, _) =>
        {
            if (_filling || box.SelectedIndex < 0)
            {
                return;
            }

            var next = box.SelectedIndex == 0 ? null : found[box.SelectedIndex - 1];
            if (next?.Id != _host.ChosenAgent?.Id)
            {
                _host.SetAgentProvider(next);
            }
        };
        return Row("Ask with", box);
    }
}

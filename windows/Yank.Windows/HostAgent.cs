// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Diagnostics;

namespace Yank.Windows;

/// <summary>The person's own Claude Code or Codex as an optional provider that answers as cards. Yank stores no key for it.</summary>
internal sealed partial class Host
{
    private const string KeyAgentProvider = "ai.agent";

    private string _agentProviderId = "";

    /// <summary>The agent chosen to answer requests, or null when the person chose none.</summary>
    public AgentTool? ChosenAgent => AgentTool.Find(_agentProviderId);

    private string AskAgentTitle => ChosenAgent?.Title ?? "";

    private void LoadAgentSettings() => _agentProviderId = Database.GetSetting(KeyAgentProvider) ?? "";

    public void SetAgentProvider(AgentTool? tool)
    {
        _agentProviderId = tool?.Id ?? "";
        if (tool is null)
        {
            Database.DeleteSetting(KeyAgentProvider);
        }
        else
        {
            Database.SetSetting(KeyAgentProvider, tool.Id);
        }

        Changed?.Invoke();
    }

    /// <summary>Whether the agent's command was found the last time Yank looked.</summary>
    public bool AgentFound(AgentTool tool) => AgentLocator.Remembered(Database, tool) is not null;

    /// <summary>Looks for the agents' commands again, on a worker so the window stays free.</summary>
    public void LookForAgents() => _ = LookForAgentsAsync();

    private async Task LookForAgentsAsync()
    {
        try
        {
            await Task.Run(() =>
            {
                foreach (var tool in AgentTool.All)
                {
                    AgentLocator.Locate(Database, tool);
                }
            });
        }
        catch (Exception ex)
        {
            Log.Write("Agent", ex);
            ShowHud("Yank could not look for your agents", undo: false);
        }

        Changed?.Invoke();
    }

    /// <summary>The agent is chosen, so actions that need one can be offered. Without one they are hidden.</summary>
    public bool CanAskAgent => ChosenAgent is not null;

    /// <summary>Asks the chosen agent. Only an explicit Ask starts it; typing never does.</summary>
    public void AskAgent(string question) =>
        StartAgent(question, (tool, command, token) => AgentProvider.AskAsync(tool, command, question, token));

    /// <summary>Runs one request to the chosen agent and shows its answer as a card. The label says what was asked.</summary>
    private void StartAgent(string label, Func<AgentTool, AgentCommand, CancellationToken, Task<string>> request)
    {
        HidePanels();
        if (ChosenAgent is not { } tool)
        {
            return;
        }

        _ = AskAgentAsync(tool, label, request);
    }

    private async Task AskAgentAsync(AgentTool tool, string label, Func<AgentTool, AgentCommand, CancellationToken, Task<string>> request)
    {
        var token = _agentCard.ShowAsking(tool.Title, label);
        var started = Stopwatch.StartNew();
        void AskAgain() => StartAgent(label, request);
        try
        {
            var command = await Task.Run(() => AgentLocator.Find(Database, tool), token);
            if (command is null)
            {
                _agentCard.ShowError(tool.Title + " was not found on this PC.", AskAgain);
                return;
            }

            var answer = await Task.Run(() => request(tool, command, token), token);
            if (!token.IsCancellationRequested)
            {
                _agentCard.ShowCard(AgentCard.Parse(answer), tool.Title, started.Elapsed, AskAgain);
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch (InvalidOperationException ex)
        {
            _agentCard.ShowError(ex.Message, AskAgain);
        }
        catch (Exception ex)
        {
            Log.Write("Agent", ex);
            _agentCard.ShowError("Could not ask " + tool.Title + ".", AskAgain);
        }
    }

    public void CopyAnswer(string text)
    {
        CopyText(text, false);
        ShowHud("Copied", undo: false);
    }
}

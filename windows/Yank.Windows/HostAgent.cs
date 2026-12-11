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

    /// <summary>The agents the person can pick for one request: the chosen one first, then every other the last look found on this PC.</summary>
    public IReadOnlyList<AgentTool> AgentChoices() =>
        AgentTool.All.Where(tool => tool == ChosenAgent || AgentFound(tool)).OrderBy(tool => tool == ChosenAgent ? 0 : 1).ToArray();

    /// <summary>Asks an agent. Only an explicit Ask starts it; typing never does.</summary>
    public void AskAgent(string question, AgentTool? choice = null) =>
        StartAgent(question, (tool, command, token) => AgentProvider.AskAsync(tool, command, question, token), choice);

    /// <summary>Runs one request to the chosen agent, or to <paramref name="choice"/> when the person picked another for this one, and shows its answer as a page of the panel.</summary>
    private void StartAgent(string label, Func<AgentTool, AgentCommand, CancellationToken, Task<string>> request, AgentTool? choice = null)
    {
        if ((choice ?? ChosenAgent) is not { } tool)
        {
            return;
        }

        _ = AskAgentAsync(tool, label, request);
    }

    private async Task AskAgentAsync(AgentTool tool, string label, Func<AgentTool, AgentCommand, CancellationToken, Task<string>> request)
    {
        using var asking = new CancellationTokenSource();
        var token = asking.Token;
        ShowPage(AgentCardView.Asking(tool.Title, label, asking.Cancel));
        var started = Stopwatch.StartNew();
        void AskAgain() => StartAgent(label, request, tool);
        try
        {
            var command = await Task.Run(() => AgentLocator.Find(Database, tool), token);
            if (command is null)
            {
                ShowPage(AgentCardView.Error(tool.Title, tool.Title + " was not found on this PC.", AskAgain));
                return;
            }

            var answer = await Task.Run(() => request(tool, command, token), token);
            if (!token.IsCancellationRequested)
            {
                ShowPage(AgentCardView.Card(AgentCard.Parse(answer), tool.Title, started.Elapsed, AskAgain, CopyAnswer));
            }
        }
        catch (Exception) when (token.IsCancellationRequested)
        {
        }
        catch (InvalidOperationException ex)
        {
            ShowPage(AgentCardView.Error(tool.Title, ex.Message, AskAgain));
        }
        catch (Exception ex)
        {
            Log.Write("Agent", ex);
            ShowPage(AgentCardView.Error(tool.Title, "Could not ask " + tool.Title + ".", AskAgain));
        }
    }

    public void CopyAnswer(string text)
    {
        CopyText(text, false);
        ShowHud("Copied", undo: false);
    }
}

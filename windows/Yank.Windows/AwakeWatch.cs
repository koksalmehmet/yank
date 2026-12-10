// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.ComponentModel;
using System.Diagnostics;
using System.Management;
using System.Runtime.InteropServices;

namespace Yank.Windows;

/// <summary>A running program, told apart from a later one that reuses its number by when it started.</summary>
internal readonly record struct ProgramKey(int Id, DateTime StartedUtc);

/// <summary>A running program. Its command line is read only for node, whose name does not say which program it runs. <paramref name="IoBytes"/> is everything it has read, written or sent since it started: its output, its files and its network.</summary>
internal sealed record RunningProgram(ProgramKey Key, string Name, string Title, TimeSpan Cpu, string CommandLine, ulong IoBytes = 0);

/// <summary>An agent the person may run, the name of its process, and the folder of its npm package when npm installs it to run under node.</summary>
internal sealed record AgentKind(string Label, string ProcessName, string? NodePackage = null);

internal static class Programs
{
    private const string NodeProcess = "node";
    private const string NodeCommandLineQuery = "SELECT ProcessId, CommandLine FROM Win32_Process WHERE Name = 'node.exe'";

    public static readonly IReadOnlyList<AgentKind> Agents =
    [
        new("Claude Code", "claude", @"@anthropic-ai\claude-code"),
        new("Codex", "codex", @"@openai\codex"),
        new("Gemini CLI", "gemini", @"@google\gemini-cli"),
        new("Grok", "grok"),
        new("Aider", "aider"),
        new("Cursor Agent", "cursor-agent"),
    ];

    /// <summary>Every program Yank may look at. A program owned by another account or protected by Windows cannot be read, so it is left out.</summary>
    public static IReadOnlyList<RunningProgram> Running()
    {
        var found = new List<RunningProgram>();
        foreach (var process in Process.GetProcesses())
        {
            try
            {
                found.Add(new RunningProgram(new ProgramKey(process.Id, process.StartTime.ToUniversalTime()), process.ProcessName, process.MainWindowTitle, process.TotalProcessorTime, "", Native.ProcessIoBytes(process.Id) ?? 0));
            }
            catch (Exception ex) when (ex is Win32Exception or InvalidOperationException or NotSupportedException)
            {
                continue;
            }
            finally
            {
                process.Dispose();
            }
        }

        if (found.Any(static program => IsNode(program)))
        {
            var lines = NodeCommandLines();
            for (var index = 0; index < found.Count; index++)
            {
                if (IsNode(found[index]) && lines.TryGetValue(found[index].Key.Id, out var line))
                {
                    found[index] = found[index] with { CommandLine = line };
                }
            }
        }

        return found;
    }

    private static bool IsNode(RunningProgram program) => string.Equals(program.Name, NodeProcess, StringComparison.OrdinalIgnoreCase);

    /// <summary>The command line of each node process, by process number, which tells which agent an npm install is running. Empty when Windows will not say.</summary>
    private static Dictionary<int, string> NodeCommandLines()
    {
        var lines = new Dictionary<int, string>();
        try
        {
            using var search = new ManagementObjectSearcher(NodeCommandLineQuery);
            using var rows = search.Get();
            foreach (var row in rows)
            {
                using (row)
                {
                    if (row["ProcessId"] is uint id && row["CommandLine"] is string line)
                    {
                        lines[(int)id] = line;
                    }
                }
            }
        }
        catch (Exception ex) when (ex is ManagementException or COMException or UnauthorizedAccessException or InvalidCastException)
        {
            Log.Write("Programs", ex);
        }

        return lines;
    }

    public static IReadOnlyList<RunningProgram> RunningAgents() =>
        Running().Where(static program => AgentOf(program) is not null).ToArray();

    public static AgentKind? AgentOf(RunningProgram program) =>
        Agents.FirstOrDefault(agent => string.Equals(agent.ProcessName, program.Name, StringComparison.OrdinalIgnoreCase)
            || (agent.NodePackage is { } package && IsNode(program) && program.CommandLine.Replace('/', '\\').Contains(package, StringComparison.OrdinalIgnoreCase)));

    /// <summary>The name the person knows the programs by: the agent's name when they are all one agent, else a plain word.</summary>
    public static string AgentLabel(IEnumerable<RunningProgram> programs)
    {
        var labels = programs.Select(static program => AgentOf(program)?.Label ?? program.Name).Distinct(StringComparer.Ordinal).ToArray();
        return labels.Length == 1 ? labels[0] : "Agents";
    }
}

internal enum WatchOutcome
{
    Running,
    Finished,
    Stalled,
}

/// <summary>Watches a set of programs and says when they have all ended, or have been quiet for too long: no processor time and no output, files or network.</summary>
internal sealed class AwakeWatch
{
    /// <summary>Less than this share of one processor, summed over the programs, counts as quiet.</summary>
    public const double QuietCpuShare = 0.01;

    public const double QuietIoBytesPerSecond = 2048;

    /// <summary>How long the programs stay quiet before the person is told.</summary>
    public static readonly TimeSpan StallAfter = TimeSpan.FromMinutes(10);

    private readonly Func<IReadOnlyList<RunningProgram>> _select;
    private Dictionary<ProgramKey, TimeSpan> _lastCpu = [];
    private Dictionary<ProgramKey, ulong> _lastIo = [];
    private DateTime _lastAt;
    private DateTime? _quietSince;
    private bool _stalledTold;

    /// <param name="select">Picks the programs to watch from everything running, each time.</param>
    public AwakeWatch(Func<IReadOnlyList<RunningProgram>> select, string label, DateTime now)
    {
        _select = select;
        Label = label;
        StartedAt = now;
        _lastAt = now;
    }

    public string Label { get; private set; }

    public DateTime StartedAt { get; }

    /// <summary>Looks again. Returns Finished when none of the programs run any more, and Stalled once, after they have been quiet for the set time.</summary>
    public WatchOutcome Sample(DateTime now)
    {
        var programs = _select();
        if (programs.Count == 0)
        {
            return WatchOutcome.Finished;
        }

        Label = Programs.AgentLabel(programs);
        var cpu = programs.ToDictionary(static program => program.Key, static program => program.Cpu);
        var io = programs.ToDictionary(static program => program.Key, static program => program.IoBytes);
        var elapsed = (now - _lastAt).TotalSeconds;
        var used = 0.0;
        var moved = 0.0;
        var measured = false;
        foreach (var (key, total) in cpu)
        {
            if (_lastCpu.TryGetValue(key, out var before))
            {
                used += (total - before).TotalSeconds;
                measured = true;
            }
        }

        foreach (var (key, total) in io)
        {
            if (_lastIo.TryGetValue(key, out var before) && total > before)
            {
                moved += total - before;
            }
        }

        _lastCpu = cpu;
        _lastIo = io;
        _lastAt = now;
        if (!measured || elapsed <= 0)
        {
            return WatchOutcome.Running;
        }

        if (used / elapsed >= QuietCpuShare || moved / elapsed >= QuietIoBytesPerSecond)
        {
            _quietSince = null;
            _stalledTold = false;
            return WatchOutcome.Running;
        }

        _quietSince ??= now;
        if (!_stalledTold && now - _quietSince >= StallAfter)
        {
            _stalledTold = true;
            return WatchOutcome.Stalled;
        }

        return WatchOutcome.Running;
    }
}

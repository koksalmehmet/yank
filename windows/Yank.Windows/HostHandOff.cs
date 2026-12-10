// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

using System.Diagnostics;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using Windows.Storage.Pickers;

namespace Yank.Windows;

/// <summary>
/// Sends a clip to Claude Code or Codex as the first prompt of a session in the person's terminal. The prompt goes in a
/// file only the person can read. A small fixed script reads it into one argument and deletes it, and the folder, the
/// file and the command reach the script as arguments, so nothing the clip says is ever part of a shell command line.
/// </summary>
internal sealed partial class Host
{
    private const string KeyHandOffFolder = "handoff.folder";
    private const string HandOffFolderName = "handoff";
    private const string HandOffScriptName = "hand-off.ps1";
    private const int HandOffTextLimit = 20_000;
    private const string HandOffIntro = "From Yank: I copied this on my PC. Read it, then ask me what I want done with it.";
    private const string HandOffSavedIntro = "From Yank: I saved this on my PC. Read it, then ask me what I want done with it.";
    private const char TerminalSeparator = ';';
    private static readonly TimeSpan HandOffStale = TimeSpan.FromHours(24);

    // The script is fixed text. PowerShell 5.1 hands a native command its arguments without escaping quotes, so the
    // prompt is escaped the way the command line rules expect before it is passed.
    private const string HandOffScript = """
        param(
            [Parameter(Mandatory = $true)][string]$PromptFile,
            [Parameter(Mandatory = $true)][string]$Folder,
            [Parameter(Mandatory = $true)][string]$Program,
            [string]$Script = ''
        )
        $prompt = [System.IO.File]::ReadAllText($PromptFile, [System.Text.Encoding]::UTF8)
        [System.IO.File]::Delete($PromptFile)
        Set-Location -LiteralPath $Folder
        $argument = ($prompt -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1'
        if ($Script -ne '') { & $Program $Script $argument } else { & $Program $argument }
        """;

    /// <summary>The folder hand-offs start in, or empty when none is chosen.</summary>
    public string HandOffFolder => Database.GetSetting(KeyHandOffFolder) is { Length: > 0 } folder && Directory.Exists(folder) ? folder : "";

    /// <summary>The agents a hand-off can go to, which are the ones whose command was found.</summary>
    public IReadOnlyList<AgentTool> HandOffAgents => AgentTool.All.Where(AgentFound).ToArray();

    /// <summary>Asks for the folder, with the picker owned by the window whose handle is <paramref name="owner"/>.</summary>
    public void ChooseHandOffFolder(nint owner) => _ = PickHandOffFolderAsync(owner);

    private async Task<string?> PickHandOffFolderAsync(nint owner)
    {
        try
        {
            var picker = new FolderPicker { SuggestedStartLocation = PickerLocationId.DocumentsLibrary };
            picker.FileTypeFilter.Add("*");
            WinRT.Interop.InitializeWithWindow.Initialize(picker, owner);
            var folder = await picker.PickSingleFolderAsync();
            if (folder is null)
            {
                return null;
            }

            Database.SetSetting(KeyHandOffFolder, folder.Path);
            Changed?.Invoke();
            return folder.Path;
        }
        catch (Exception ex)
        {
            Log.Write("HandOff", ex);
            ShowHud("Could not open the folder picker", undo: false);
            return null;
        }
    }

    /// <summary>The "handOffToAgent" command: hands the newest clip to the agent chosen in Settings, or to the first one found.</summary>
    private void HandOffNewestClip()
    {
        if (!RequireUnlocked("Unlock Yank to hand off a clip."))
        {
            return;
        }

        var tool = ChosenAgent is { } chosen && AgentFound(chosen) ? chosen : HandOffAgents.FirstOrDefault();
        if (tool is null)
        {
            ShowHud("No agent was found on this PC", undo: false);
            return;
        }

        var newest = Database.ListLiveClips().MaxBy(static summary => summary.Changed);
        if (newest is null || Database.FindClip(newest.Id) is not { } clip)
        {
            ShowHud("There is no clip to hand off", undo: false);
            return;
        }

        HandOff(clip, tool);
    }

    public void HandOff(ClipRecord clip, AgentTool tool)
    {
        HidePanels();
        _ = HandOffAsync(directory => HandOffPrompt(clip, directory), tool);
    }

    public void HandOffSaved(string id, AgentTool tool)
    {
        HidePanels();
        _ = HandOffSavedAsync(id, tool);
    }

    private async Task HandOffSavedAsync(string id, AgentTool tool)
    {
        Func<string, string> prompt;
        try
        {
            if (SavedItems.Find(id) is not { IsDeleted: false } record)
            {
                return;
            }

            var text = await FullTextAsync(record);
            var content = record.Kind is SavedRecord.KindFile or SavedRecord.KindVoice ? await SavedContentAsync(record, SavedRecord.FileContent) : null;
            prompt = _ => HandOffSavedPrompt(record, text, content?.Path);
        }
        catch (Exception ex)
        {
            Log.Write("HandOff", ex);
            ShowHud("Could not hand this to " + tool.Title, undo: false);
            return;
        }

        await HandOffAsync(prompt, tool);
    }

    private async Task HandOffAsync(Func<string, string> prompt, AgentTool tool)
    {
        try
        {
            var command = await Task.Run(() => AgentLocator.Find(Database, tool));
            if (command is null)
            {
                ShowHud(tool.Title + " was not found on this PC", undo: false);
                return;
            }

            var folder = HandOffFolder.Length > 0 ? HandOffFolder : await PickHandOffFolderAsync(Chrome.Handle(_anchor));
            if (folder is null)
            {
                return;
            }

            await Task.Run(() => StartHandOff(prompt, command, folder));
            ShowHud("Opened " + tool.Title + " in " + Path.GetFileName(folder.TrimEnd(Path.DirectorySeparatorChar)), undo: false);
        }
        catch (InvalidOperationException ex)
        {
            ShowHud(ex.Message, undo: false);
        }
        catch (Exception ex)
        {
            Log.Write("HandOff", ex);
            ShowHud("Could not hand this to " + tool.Title, undo: false);
        }
    }

    private static void StartHandOff(Func<string, string> buildPrompt, AgentCommand command, string folder)
    {
        var directory = PrepareHandOffDirectory();
        var prompt = buildPrompt(directory);
        var name = Guid.NewGuid().ToString("N");
        var promptFile = Path.Combine(directory, name + ".prompt");
        var script = Path.Combine(directory, HandOffScriptName);
        foreach (var path in new[] { promptFile, folder, command.Program })
        {
            if (path.Contains(TerminalSeparator, StringComparison.Ordinal))
            {
                throw new InvalidOperationException("Yank cannot start a terminal with a ';' in a folder or file name.");
            }
        }

        File.WriteAllText(promptFile, prompt, new UTF8Encoding(false));
        try
        {
            if (!File.Exists(script) || File.ReadAllText(script) != HandOffScript)
            {
                File.WriteAllText(script, HandOffScript, new UTF8Encoding(false));
            }

            var shell = Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");
            var terminal = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Microsoft", "WindowsApps", "wt.exe");
            var start = new ProcessStartInfo { UseShellExecute = false };
            if (File.Exists(terminal))
            {
                start.FileName = terminal;
                start.ArgumentList.Add(shell);
            }
            else
            {
                start.FileName = shell;
            }

            foreach (var argument in new[] { "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-NoExit", "-File", script, "-PromptFile", promptFile, "-Folder", folder, "-Program", command.Program })
            {
                start.ArgumentList.Add(argument);
            }

            if (command.LeadingArguments.Count == 1)
            {
                start.ArgumentList.Add("-Script");
                start.ArgumentList.Add(command.LeadingArguments[0]);
            }

            Process.Start(start)?.Dispose();
        }
        catch
        {
            File.Delete(promptFile);
            throw;
        }
    }

    /// <summary>The prompt: what was copied, where it came from, and the path of a picture when the clip is one.</summary>
    private static string HandOffPrompt(ClipRecord clip, string directory)
    {
        var text = new StringBuilder(HandOffIntro).Append("\n\n");
        if (!string.IsNullOrWhiteSpace(clip.SourceApp))
        {
            text.Append("Copied from ").Append(clip.SourceApp).Append(".\n\n");
        }

        switch (clip.Kind)
        {
            case "image" when clip.Image is { Length: > 0 } png:
                var picture = Path.Combine(directory, Guid.NewGuid().ToString("N") + ".png");
                File.WriteAllBytes(picture, png);
                text.Append("A picture I copied is saved at ").Append(picture).Append('.');
                break;
            case "files":
                text.Append("Files I copied:\n");
                foreach (var path in clip.Body.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                {
                    text.Append("- ").Append(path).Append('\n');
                }

                break;
            default:
                AppendFencedText(text, "Clipboard", clip.FullText);
                break;
        }

        return text.ToString();
    }

    private static string HandOffSavedPrompt(SavedRecord record, string text, string? filePath)
    {
        var prompt = new StringBuilder(HandOffSavedIntro).Append("\n\n").Append("Saved item: ").Append(record.DisplayName).Append('\n');
        if (record.Address is { Length: > 0 } address)
        {
            prompt.Append("Address: ").Append(address).Append('\n');
        }

        if (filePath is not null)
        {
            prompt.Append("File: ").Append(filePath).Append('\n');
        }

        if (text.Trim().Length > 0)
        {
            prompt.Append('\n');
            AppendFencedText(prompt, "Text", text);
        }

        return prompt.ToString();
    }

    private static void AppendFencedText(StringBuilder prompt, string label, string full)
    {
        var body = TextLimits.Cut(full, HandOffTextLimit);
        var fence = new string('`', Math.Max(3, LongestRun(body, '`') + 1));
        prompt.Append(label).Append(":\n").Append(fence).Append('\n').Append(body).Append('\n').Append(fence).Append('\n');
        if (body.Length < full.Length)
        {
            prompt.Append("The text was cut after ").Append(HandOffTextLimit).Append(" characters.\n");
        }
    }

    private static int LongestRun(string text, char symbol)
    {
        var longest = 0;
        var run = 0;
        foreach (var character in text)
        {
            run = character == symbol ? run + 1 : 0;
            longest = Math.Max(longest, run);
        }

        return longest;
    }

    /// <summary>Makes the folder only the person can open, and clears what an earlier hand-off left behind.</summary>
    private static string PrepareHandOffDirectory()
    {
        var path = Path.Combine(Paths.DataDirectory, HandOffFolderName);
        var directory = new DirectoryInfo(path);
        directory.Create();
        var user = WindowsIdentity.GetCurrent().User ?? throw new InvalidOperationException("Windows did not say who you are.");
        var security = new DirectorySecurity();
        security.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        security.AddAccessRule(new FileSystemAccessRule(user, FileSystemRights.FullControl, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
        directory.SetAccessControl(security);
        var cutoff = DateTime.UtcNow - HandOffStale;
        foreach (var file in directory.EnumerateFiles().Where(file => file.Name != HandOffScriptName && file.LastWriteTimeUtc < cutoff))
        {
            file.Delete();
        }

        return path;
    }
}

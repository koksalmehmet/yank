// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Core;

[Flags]
public enum CommandPlaces
{
    None = 0,
    Launcher = 1,
    Tray = 2,
    Settings = 4,
}

public sealed record YankCommand(
    string Id,
    string Title,
    IReadOnlyList<string> Keywords,
    CommandPlaces Places,
    string Shortcut,
    string Detail)
{
    public bool ShownIn(CommandPlaces place) => (Places & place) != 0;
}

public static class CommandCatalog
{
    public const string LauncherId = "openYank";
    public const string ClipboardId = "clipboardHistory";
    public const string SettingsId = "settings";
    public const string PauseId = "pauseCapture";
    public const string IgnoreId = "ignoreNextCopy";
    public const string SequenceId = "pasteSequence";
    public const string QuitId = "quit";

    private static readonly YankCommand[] All =
    [
        new(LauncherId, "Open Yank", ["launcher", "search", "yank"], CommandPlaces.Launcher | CommandPlaces.Settings, "Alt+Space", ""),
        new(ClipboardId, "Clipboard History", ["clipboard", "history", "paste"], CommandPlaces.Launcher | CommandPlaces.Settings, "Ctrl+Shift+V", ""),
        new(SettingsId, "Settings", ["settings", "preferences"], CommandPlaces.Launcher | CommandPlaces.Tray, "Ctrl+,", ""),
        new(PauseId, "Pause capture", ["pause", "capture"], CommandPlaces.Launcher | CommandPlaces.Tray, "Alt+Click", ""),
        new(IgnoreId, "Ignore next copy", ["ignore", "skip", "copy"], CommandPlaces.Launcher | CommandPlaces.Tray, "", ""),
        new(SequenceId, "Paste last 5 clips", ["paste", "sequence", "multiple", "last"], CommandPlaces.Launcher | CommandPlaces.Tray, "", ""),
        new("grabText", "Grab Text", ["ocr", "text", "screen", "capture"], CommandPlaces.Launcher, "", "Read the text on the screen"),
        new("pickColour", "Pick Colour", ["color", "colour", "eyedropper", "hex"], CommandPlaces.Launcher, "", ""),
        new("translate", "Translate", ["translate", "language"], CommandPlaces.Launcher, "", ""),
        new("awakeOneHour", "Keep Awake for 1 hour", ["awake", "sleep", "caffeinate"], CommandPlaces.Launcher, "", ""),
        new("awakeThreeHours", "Keep Awake for 3 hours", ["awake", "sleep", "caffeinate"], CommandPlaces.Launcher, "", ""),
        new("awakeUntilOff", "Keep Awake until turned off", ["awake", "sleep", "caffeinate"], CommandPlaces.Launcher, "", ""),
        new("allowSleep", "Allow Sleep", ["awake", "sleep"], CommandPlaces.Launcher, "", ""),
        new("searchFiles", "Search Files", ["files", "find", "documents"], CommandPlaces.Launcher, "", ""),
        new("webSearch", "Search the web", ["web", "search", "internet"], CommandPlaces.Launcher, "", ""),
        new(QuitId, "Quit", ["quit", "exit"], CommandPlaces.Tray, "", ""),
    ];

    public static IReadOnlyList<YankCommand> For(CommandPlaces place)
    {
        var found = new List<YankCommand>();
        foreach (var command in All)
        {
            if (command.ShownIn(place))
            {
                found.Add(command);
            }
        }

        return found;
    }

    public static YankCommand? Find(string id)
    {
        foreach (var command in All)
        {
            if (command.Id == id)
            {
                return command;
            }
        }

        return null;
    }
}

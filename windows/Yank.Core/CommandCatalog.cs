// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Core;

public sealed record YankCommand(string Id, string Title, IReadOnlyList<string> Keywords, string Shortcut);

public static class CommandCatalog
{
    public const string SettingsId = "settings";
    public const string PauseId = "pauseCapture";
    public const string SequenceId = "pasteSequence";

    private static readonly YankCommand[] All =
    [
        new(SettingsId, "Settings", ["settings", "preferences"], "Ctrl+,"),
        new(PauseId, "Pause", ["pause", "capture"], "Alt+Click"),
        new(SequenceId, "Paste last 5 clips", ["paste", "sequence", "multiple", "last"], ""),
        new("pastePlain", "Paste as plain text", ["paste", "plain", "text", "format"], "Ctrl+Alt+Shift+V"),
        new("cleanLink", "Clean link on clipboard", ["link", "clean", "tracking", "url"], ""),
        new("emptyClipboardSoon", "Empty the clipboard in 1 minute", ["clear", "clipboard", "empty", "wipe"], ""),
        new("captureArea", "Capture area", ["screenshot", "screen", "capture", "area", "snip"], ""),
        new("grabText", "Grab text", ["ocr", "text", "screen", "capture"], ""),
        new("pickColour", "Pick colour", ["color", "colour", "eyedropper", "hex"], ""),
        new("translate", "Translate", ["translate", "language"], ""),
        new("awakeOneHour", "Keep awake for 1 hour", ["awake", "sleep", "caffeinate"], ""),
        new("awakeThreeHours", "Keep awake for 3 hours", ["awake", "sleep", "caffeinate"], ""),
        new("awakeUntilOff", "Keep awake until turned off", ["awake", "sleep", "caffeinate"], ""),
        new("allowSleep", "Allow sleep", ["awake", "sleep"], ""),
    ];

    public static IReadOnlyList<YankCommand> Searchable => All;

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

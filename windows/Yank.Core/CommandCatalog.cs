// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Core;

/// <summary>A command. <paramref name="PanelTitle"/> is the short name the panel shows under a heading that already says what the group is.</summary>
public sealed record YankCommand(string Id, string Title, IReadOnlyList<string> Keywords, string Shortcut, string? PanelTitle = null);

public static class CommandCatalog
{
    public const string SettingsId = "settings";
    public const string PauseId = "pauseCapture";
    public const string SequenceId = "pasteSeveral";
    public const string RestoreWindowId = "restoreWindow";

    private static readonly YankCommand[] All =
    [
        new(SettingsId, "Settings", ["settings", "preferences"], "Ctrl+,"),
        new(PauseId, "Pause", ["pause", "capture"], "Alt+Click"),
        new(SequenceId, "Paste last 5 clips", ["paste", "sequence", "multiple", "last"], ""),
        new("pastePlainText", "Paste as plain text", ["paste", "plain", "text", "format"], "Ctrl+Alt+Shift+V"),
        new("cleanLink", "Clean link on clipboard", ["link", "clean", "tracking", "url"], ""),
        new("emptyClipboardLater", "Empty the clipboard in 1 minute", ["clear", "clipboard", "empty", "wipe"], ""),
        new("captureArea", "Capture area", ["screenshot", "screen", "capture", "area", "snip"], ""),
        new("grabText", "Grab text", ["ocr", "text", "screen", "capture"], ""),
        new("readQR", "Read QR code", ["qr", "code", "scan", "barcode", "screen"], ""),
        new("pickColour", "Pick colour", ["color", "colour", "eyedropper", "hex"], ""),
        new("note", "New note", ["note", "write", "saved", "jot"], ""),
        new("save", "Save to Yank", ["save", "selection", "file", "library", "keep"], ""),
        new("readAloud", "Read aloud", ["read", "aloud", "speak", "voice", "listen", "selection"], ""),
        new("digest", "Show daily digest", ["digest", "morning", "overnight", "summary", "today"], ""),
        new("meeting", "Record meeting", ["meeting", "record", "call", "transcript", "minutes", "notes"], ""),
        new("dictate", "Dictate", ["dictate", "voice", "speak", "talk", "microphone", "type"], ""),
        new("pasteLastDictation", "Paste last dictation", ["paste", "dictate", "dictation", "voice", "again"], ""),
        new("translate", "Translate", ["translate", "language"], ""),
        new(KeepAwakeForAgentsId, "Keep awake while an agent runs", ["awake", "sleep", "agent", "claude", "codex", "caffeinate"], "", "While Claude Code runs"),
        new("keepAwakeUntilCommandEnds", "Keep awake until a command ends…", ["awake", "sleep", "command", "program", "wait", "caffeinate"], "", "Until a command ends…"),
        new("awakeOneHour", "Keep awake for 1 hour", ["awake", "sleep", "caffeinate"], "", "For 1 hour"),
        new("awakeThreeHours", "Keep awake for 3 hours", ["awake", "sleep", "caffeinate"], "", "For 3 hours"),
        new("awakeIndefinitely", "Keep awake until turned off", ["awake", "sleep", "caffeinate"], "", "Until turned off"),
        new(AllowSleepId, "Allow sleep", ["awake", "sleep"], ""),
        new("handOffToAgent", "Hand off to agent", ["agent", "claude", "codex", "hand off", "send", "terminal"], ""),
        new("leftHalf", "Left half", ["window", "snap", "layout", "left", "half"], ""),
        new("rightHalf", "Right half", ["window", "snap", "layout", "right", "half"], ""),
        new("topHalf", "Top half", ["window", "snap", "layout", "top", "half"], ""),
        new("bottomHalf", "Bottom half", ["window", "snap", "layout", "bottom", "half"], ""),
        new("topLeft", "Top left", ["window", "snap", "layout", "quarter", "corner"], ""),
        new("topRight", "Top right", ["window", "snap", "layout", "quarter", "corner"], ""),
        new("bottomLeft", "Bottom left", ["window", "snap", "layout", "quarter", "corner"], ""),
        new("bottomRight", "Bottom right", ["window", "snap", "layout", "quarter", "corner"], ""),
        new("leftThird", "Left third", ["window", "snap", "layout", "third"], ""),
        new("centerThird", "Center third", ["window", "snap", "layout", "third", "centre"], ""),
        new("rightThird", "Right third", ["window", "snap", "layout", "third"], ""),
        new("leftTwoThirds", "Left two thirds", ["window", "snap", "layout", "third"], ""),
        new("rightTwoThirds", "Right two thirds", ["window", "snap", "layout", "third"], ""),
        new("maximize", "Maximize", ["window", "snap", "layout", "full", "maximise"], ""),
        new("center", "Center", ["window", "snap", "layout", "middle", "centre"], ""),
        new("nextDisplay", "Next display", ["window", "layout", "monitor", "screen", "move"], ""),
        new(RestoreWindowId, "Restore window", ["window", "layout", "undo", "back"], ""),
    ];

    public const string KeepAwakeForAgentsId = "keepAwakeForAgents";
    public const string AllowSleepId = "allowSleep";

    private static readonly HashSet<string> KeepAwakeIds =
        [KeepAwakeForAgentsId, "keepAwakeUntilCommandEnds", "awakeOneHour", "awakeThreeHours", "awakeIndefinitely", AllowSleepId];

    public static IReadOnlyList<YankCommand> Searchable => All;

    /// <summary>Whether the panel files the command under "Keep awake".</summary>
    public static bool IsKeepAwake(string id) => KeepAwakeIds.Contains(id);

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

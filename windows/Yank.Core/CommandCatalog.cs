// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

namespace Yank.Core;

/// <summary>
/// A command. <paramref name="PanelTitle"/> is the short name the panel shows under a heading that already says what the group is.
/// A command with <paramref name="GlobalKey"/> runs from its <paramref name="Shortcut"/> in any program.
/// </summary>
public sealed record YankCommand(string Id, string Title, IReadOnlyList<string> Keywords, string Shortcut, string? PanelTitle = null, bool GlobalKey = false);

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
        new("save", "Save to Yank", ["save", "selection", "file", "library", "keep"], "Ctrl+Alt+S"),
        new("readAloud", "Read aloud", ["read", "aloud", "speak", "voice", "listen", "selection"], ""),
        new("digest", "Show daily digest", ["digest", "morning", "overnight", "summary", "today"], ""),
        new("meeting", "Record meeting", ["meeting", "record", "call", "transcript", "minutes", "notes"], ""),
        new("dictate", "Dictate", ["dictate", "voice", "speak", "talk", "microphone", "type"], ""),
        new("voiceMemo", "Record voice memo", ["voice", "memo", "record", "audio", "microphone", "note", "saved"], ""),
        new("pasteLastDictation", "Paste last dictation", ["paste", "dictate", "dictation", "voice", "again"], "Ctrl+Alt+Shift+D", GlobalKey: true),
        new("translate", "Translate", ["translate", "language"], ""),
        new(KeepAwakeForAgentsId, "Keep awake while an agent runs", ["awake", "sleep", "agent", "claude", "codex", "caffeinate"], "", "While Claude Code runs"),
        new("keepAwakeUntilCommandEnds", "Keep awake until a command ends…", ["awake", "sleep", "command", "program", "wait", "caffeinate"], "", "Until a command ends…"),
        new("awakeOneHour", "Keep awake for 1 hour", ["awake", "sleep", "caffeinate"], "", "For 1 hour"),
        new("awakeThreeHours", "Keep awake for 3 hours", ["awake", "sleep", "caffeinate"], "", "For 3 hours"),
        new("awakeIndefinitely", "Keep awake until turned off", ["awake", "sleep", "caffeinate"], "", "Until turned off"),
        new(AllowSleepId, "Allow sleep", ["awake", "sleep"], ""),
        new("handOffToAgent", "Hand off to agent", ["agent", "claude", "codex", "hand off", "send", "terminal"], ""),
        new("leftHalf", "Left half", ["window", "snap", "layout", "left", "half"], "Ctrl+Alt+Win+Left", GlobalKey: true),
        new("rightHalf", "Right half", ["window", "snap", "layout", "right", "half"], "Ctrl+Alt+Win+Right", GlobalKey: true),
        new("topHalf", "Top half", ["window", "snap", "layout", "top", "half"], "Ctrl+Alt+Win+Up", GlobalKey: true),
        new("bottomHalf", "Bottom half", ["window", "snap", "layout", "bottom", "half"], "Ctrl+Alt+Win+Down", GlobalKey: true),
        new("topLeft", "Top left", ["window", "snap", "layout", "quarter", "corner"], "Ctrl+Alt+Win+U", GlobalKey: true),
        new("topRight", "Top right", ["window", "snap", "layout", "quarter", "corner"], "Ctrl+Alt+Win+I", GlobalKey: true),
        new("bottomLeft", "Bottom left", ["window", "snap", "layout", "quarter", "corner"], "Ctrl+Alt+Win+J", GlobalKey: true),
        new("bottomRight", "Bottom right", ["window", "snap", "layout", "quarter", "corner"], "Ctrl+Alt+Win+K", GlobalKey: true),
        new("leftThird", "Left third", ["window", "snap", "layout", "third"], "Ctrl+Alt+Win+D", GlobalKey: true),
        new("centerThird", "Center third", ["window", "snap", "layout", "third", "centre"], "Ctrl+Alt+Win+F", GlobalKey: true),
        new("rightThird", "Right third", ["window", "snap", "layout", "third"], "Ctrl+Alt+Win+G", GlobalKey: true),
        new("leftTwoThirds", "Left two thirds", ["window", "snap", "layout", "third"], "Ctrl+Alt+Win+E", GlobalKey: true),
        new("rightTwoThirds", "Right two thirds", ["window", "snap", "layout", "third"], "Ctrl+Alt+Win+T", GlobalKey: true),
        new("maximize", "Maximize", ["window", "snap", "layout", "full", "maximise"], "Ctrl+Alt+Win+Enter", GlobalKey: true),
        new("center", "Center", ["window", "snap", "layout", "middle", "centre"], "Ctrl+Alt+Win+C", GlobalKey: true),
        new("nextDisplay", "Next display", ["window", "layout", "monitor", "screen", "move"], "Ctrl+Alt+Win+N", GlobalKey: true),
        new(RestoreWindowId, "Restore window", ["window", "layout", "undo", "back"], "Ctrl+Alt+Win+Backspace", GlobalKey: true),
    ];

    public static IReadOnlyList<YankCommand> GlobalKeyed { get; } = All.Where(static command => command.GlobalKey).ToArray();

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

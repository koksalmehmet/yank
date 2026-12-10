// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::config::Settings;
use crate::window_layout::Placement;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CommandId {
    OpenPreferences,
    OpenDevices,
    OpenFirstRun,
    TogglePauseCapture,
    IgnoreNextCopy,
    NewSavedItem,
    /// Opens a plain note in the panel.
    NewNote,
    /// Saves what is selected: a web address as a page, other text as a note.
    Save,
    /// Starts dictating, or stops the dictation that is running.
    Dictate,
    /// Types the last dictation again.
    PasteLastDictation,
    /// Pastes the newest clip as plain text.
    PastePlainText,
    /// Empties the clipboard after a while.
    EmptyClipboardLater,
    /// Reads the selected text aloud, or stops the reading.
    ReadAloud,
    /// Records a meeting, or ends the one being recorded.
    RecordMeeting,
    /// Shows the "This morning" rows at the top of the panel.
    Digest,
    CleanLink,
    PasteSeveral,
    CaptureArea,
    GrabText,
    /// Reads the QR code in an area of the screen and keeps what it holds.
    ReadQr,
    PickColour,
    KeepAwakeForAgents,
    /// Keeps the computer awake for an hour.
    AwakeOneHour,
    /// Keeps the computer awake until a program the person picks ends.
    KeepAwakeUntilCommandEnds,
    /// Keeps the computer awake until the person turns it off.
    AwakeIndefinitely,
    /// Asks the agent the person chose, and shows its answer as a card.
    Ask,
    HandOffToAgent,
    /// Moves the window that was in front when Yank opened. Only on X11.
    Layout(Placement),
    RestoreWindow,
    ClearClipboardHistory,
    Quit,
}

impl CommandId {
    /// The id every platform spells the same way (docs/planning/feature-contracts.md, "Command ids").
    pub fn id(self) -> &'static str {
        match self {
            Self::OpenPreferences => "settings",
            Self::OpenDevices => "openDevices",
            Self::OpenFirstRun => "setUpKeys",
            Self::TogglePauseCapture => "pauseCapture",
            Self::IgnoreNextCopy => "ignoreNextCopy",
            Self::NewSavedItem => "newSavedItem",
            Self::NewNote => "note",
            Self::Save => "save",
            Self::Dictate => "dictate",
            Self::PasteLastDictation => "pasteLastDictation",
            Self::PastePlainText => "pastePlainText",
            Self::EmptyClipboardLater => "emptyClipboardLater",
            Self::ReadAloud => "readAloud",
            Self::RecordMeeting => "meeting",
            Self::Digest => "digest",
            Self::CleanLink => "cleanLink",
            Self::PasteSeveral => "pasteSeveral",
            Self::CaptureArea => "captureArea",
            Self::GrabText => "grabText",
            Self::ReadQr => "readQR",
            Self::PickColour => "pickColour",
            Self::KeepAwakeForAgents => "keepAwakeForAgents",
            Self::KeepAwakeUntilCommandEnds => "keepAwakeUntilCommandEnds",
            Self::AwakeOneHour => "awakeOneHour",
            Self::AwakeIndefinitely => "awakeIndefinitely",
            Self::Ask => "ask",
            Self::HandOffToAgent => "handOffToAgent",
            Self::Layout(placement) => placement.id(),
            Self::RestoreWindow => "restoreWindow",
            Self::ClearClipboardHistory => "clearHistory",
            Self::Quit => "quit",
        }
    }

    /// The words the panel's Keep awake group uses for this command, which are shorter than its name elsewhere
    /// because the group's heading says what they are about.
    pub fn keep_awake_row_title(self) -> Option<&'static str> {
        match self {
            Self::KeepAwakeForAgents => Some("While Claude Code runs"),
            Self::KeepAwakeUntilCommandEnds => Some("Until a command ends…"),
            Self::AwakeOneHour => Some("For 1 hour"),
            Self::AwakeIndefinitely => Some("Until turned off"),
            _ => None,
        }
    }

    /// Whether this computer can run the command. A command it cannot run is not shown anywhere.
    pub fn is_available(self, settings: &Settings) -> bool {
        match self {
            Self::Ask => crate::agent_cli::chosen(settings).is_some(),
            Self::GrabText => crate::capture::text_recognition_available(),
            Self::ReadQr => crate::capture::qr_reading_available(),
            Self::Dictate | Self::PasteLastDictation => crate::audio::is_available(),
            Self::ReadAloud => crate::read_aloud::is_available(),
            Self::RecordMeeting => crate::audio::is_available(),
            Self::Layout(_) | Self::RestoreWindow => crate::window_layout::available(),
            _ => true,
        }
    }

    /// Commands that show a window of their own over the panel, which stays open until they are done.
    pub fn keeps_panel_open(self) -> bool {
        matches!(
            self,
            Self::PasteSeveral
                | Self::Ask
                | Self::HandOffToAgent
                | Self::NewNote
                | Self::RecordMeeting
                | Self::Digest
                | Self::KeepAwakeUntilCommandEnds
        )
    }

    /// Commands that act on the window behind Yank's own, so they belong in the panel only.
    pub fn acts_on_front_window(self) -> bool {
        matches!(self, Self::Layout(_) | Self::RestoreWindow)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PreferencesPageId {
    General,
    History,
    Devices,
    Commands,
}

impl PreferencesPageId {
    pub fn name(self) -> &'static str {
        match self {
            Self::General => "general",
            Self::History => "history",
            Self::Devices => "devices",
            Self::Commands => "commands",
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            Self::General => "General",
            Self::History => "History",
            Self::Devices => "Devices",
            Self::Commands => "Commands",
        }
    }

    pub fn icon_name(self) -> &'static str {
        match self {
            Self::General => "preferences-system-symbolic",
            Self::History => "document-open-recent-symbolic",
            Self::Devices => "computer-symbolic",
            Self::Commands => "system-run-symbolic",
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct CommandSpec {
    pub id: CommandId,
    pub title: &'static str,
    pub icon_name: &'static str,
    pub keywords: &'static [&'static str],
}

/// Every command the panel can find and the Commands page lists, in one place.
pub const COMMAND_CATALOGUE: &[CommandSpec] = &[
    CommandSpec {
        id: CommandId::TogglePauseCapture,
        title: "Pause",
        icon_name: "media-playback-pause-symbolic",
        keywords: &["pause", "resume", "capture", "privacy", "clipboard"],
    },
    CommandSpec {
        id: CommandId::IgnoreNextCopy,
        title: "Ignore next copy",
        icon_name: "action-unavailable-symbolic",
        keywords: &["ignore", "skip", "secret", "password", "copy"],
    },
    CommandSpec {
        id: CommandId::NewSavedItem,
        title: "New Saved item",
        icon_name: "document-new-symbolic",
        keywords: &["saved", "snippet", "template", "text", "create", "keyword"],
    },
    CommandSpec {
        id: CommandId::NewNote,
        title: "New note",
        icon_name: "document-edit-symbolic",
        keywords: &["note", "write", "jot", "text", "saved", "scratchpad"],
    },
    CommandSpec {
        id: CommandId::Save,
        title: "Save",
        icon_name: "document-save-symbolic",
        keywords: &["save", "selection", "page", "link", "library", "read later"],
    },
    CommandSpec {
        id: CommandId::Dictate,
        title: "Dictate",
        icon_name: "audio-input-microphone-symbolic",
        keywords: &["dictate", "speak", "voice", "speech", "talk", "transcribe"],
    },
    CommandSpec {
        id: CommandId::PasteLastDictation,
        title: "Paste last dictation",
        icon_name: "audio-input-microphone-symbolic",
        keywords: &["dictation", "voice", "speech", "again", "last", "type"],
    },
    CommandSpec {
        id: CommandId::PastePlainText,
        title: "Paste as plain text",
        icon_name: "edit-paste-symbolic",
        keywords: &["paste", "plain", "text", "format", "unformatted", "clean"],
    },
    CommandSpec {
        id: CommandId::EmptyClipboardLater,
        title: "Empty the clipboard in 1 minute",
        icon_name: "alarm-symbolic",
        keywords: &["clear", "clipboard", "empty", "wipe", "erase", "timer", "password"],
    },
    CommandSpec {
        id: CommandId::ReadAloud,
        title: "Read aloud",
        icon_name: "audio-speakers-symbolic",
        keywords: &["read", "aloud", "speak", "voice", "listen", "selection"],
    },
    CommandSpec {
        id: CommandId::RecordMeeting,
        title: "Record a meeting",
        icon_name: "media-record-symbolic",
        keywords: &["meeting", "record", "call", "transcript", "notes", "minutes"],
    },
    CommandSpec {
        id: CommandId::Digest,
        title: "Show daily digest",
        icon_name: "x-office-calendar-symbolic",
        keywords: &["digest", "daily", "today", "morning", "this morning", "summary", "to-do", "agent"],
    },
    CommandSpec {
        id: CommandId::PasteSeveral,
        title: "Paste several",
        icon_name: "edit-paste-symbolic",
        keywords: &["paste", "several", "multiple", "stack", "sequence", "clips"],
    },
    CommandSpec {
        id: CommandId::CleanLink,
        title: "Clean link on clipboard",
        icon_name: "insert-link-symbolic",
        keywords: &["link", "clean", "tracking", "utm", "url"],
    },
    CommandSpec {
        id: CommandId::KeepAwakeForAgents,
        title: "Keep awake for agents",
        icon_name: "system-suspend-symbolic",
        keywords: &["keep awake", "awake", "agent", "claude", "codex", "sleep", "caffeinate", "lid"],
    },
    CommandSpec {
        id: CommandId::KeepAwakeUntilCommandEnds,
        title: "Keep awake until a command ends…",
        icon_name: "utilities-terminal-symbolic",
        keywords: &["keep awake", "awake", "command", "process", "build", "sleep", "caffeinate", "until", "ends"],
    },
    CommandSpec {
        id: CommandId::AwakeOneHour,
        title: "Keep awake for 1 hour",
        icon_name: "system-suspend-symbolic",
        keywords: &["keep awake", "awake", "hour", "sleep", "caffeinate"],
    },
    CommandSpec {
        id: CommandId::AwakeIndefinitely,
        title: "Keep awake until turned off",
        icon_name: "system-suspend-symbolic",
        keywords: &["caffeinate", "awake", "sleep", "keep awake"],
    },
    CommandSpec {
        id: CommandId::Ask,
        title: "Ask your agent",
        icon_name: "dialog-question-symbolic",
        keywords: &["ask", "agent", "claude", "codex", "question", "answer", "table"],
    },
    CommandSpec {
        id: CommandId::HandOffToAgent,
        title: "Hand off to agent",
        icon_name: "utilities-terminal-symbolic",
        keywords: &["agent", "claude", "codex", "hand off", "send", "terminal"],
    },
    CommandSpec {
        id: CommandId::CaptureArea,
        title: "Capture area",
        icon_name: "applets-screenshooter-symbolic",
        keywords: &["screenshot", "capture", "area", "region", "snip", "screen"],
    },
    CommandSpec {
        id: CommandId::GrabText,
        title: "Grab text",
        icon_name: "insert-text-symbolic",
        keywords: &["ocr", "text", "screen", "capture", "copy text"],
    },
    CommandSpec {
        id: CommandId::ReadQr,
        title: "Read QR code",
        icon_name: "view-barcode-qr-symbolic",
        keywords: &["qr", "code", "scan", "barcode", "link", "screen", "capture"],
    },
    CommandSpec {
        id: CommandId::PickColour,
        title: "Pick colour",
        icon_name: "color-select-symbolic",
        keywords: &["color", "colour", "eyedropper", "hex", "picker"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::LeftHalf),
        title: "Left half",
        icon_name: "view-restore-symbolic",
        keywords: &["left", "half", "snap", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::RightHalf),
        title: "Right half",
        icon_name: "view-restore-symbolic",
        keywords: &["right", "half", "snap", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::TopHalf),
        title: "Top half",
        icon_name: "view-restore-symbolic",
        keywords: &["top", "half", "snap", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::BottomHalf),
        title: "Bottom half",
        icon_name: "view-restore-symbolic",
        keywords: &["bottom", "half", "snap", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::TopLeft),
        title: "Top left",
        icon_name: "view-restore-symbolic",
        keywords: &["top", "left", "quarter", "corner", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::TopRight),
        title: "Top right",
        icon_name: "view-restore-symbolic",
        keywords: &["top", "right", "quarter", "corner", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::BottomLeft),
        title: "Bottom left",
        icon_name: "view-restore-symbolic",
        keywords: &["bottom", "left", "quarter", "corner", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::BottomRight),
        title: "Bottom right",
        icon_name: "view-restore-symbolic",
        keywords: &["bottom", "right", "quarter", "corner", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::LeftThird),
        title: "Left third",
        icon_name: "view-restore-symbolic",
        keywords: &["left", "third", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::CentreThird),
        title: "Center third",
        icon_name: "view-restore-symbolic",
        keywords: &["center", "centre", "middle", "third", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::RightThird),
        title: "Right third",
        icon_name: "view-restore-symbolic",
        keywords: &["right", "third", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::LeftTwoThirds),
        title: "Left two thirds",
        icon_name: "view-restore-symbolic",
        keywords: &["left", "two thirds", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::RightTwoThirds),
        title: "Right two thirds",
        icon_name: "view-restore-symbolic",
        keywords: &["right", "two thirds", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::Maximise),
        title: "Maximize",
        icon_name: "view-restore-symbolic",
        keywords: &["maximize", "maximise", "full", "fill", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::Centre),
        title: "Center",
        icon_name: "view-restore-symbolic",
        keywords: &["center", "centre", "middle", "window"],
    },
    CommandSpec {
        id: CommandId::Layout(Placement::NextDisplay),
        title: "Next display",
        icon_name: "view-restore-symbolic",
        keywords: &["display", "monitor", "screen", "move", "next", "window"],
    },
    CommandSpec {
        id: CommandId::RestoreWindow,
        title: "Restore window",
        icon_name: "edit-undo-symbolic",
        keywords: &["restore", "window", "previous", "undo", "size", "layout"],
    },
    CommandSpec {
        id: CommandId::OpenPreferences,
        title: "Settings",
        icon_name: "emblem-system-symbolic",
        keywords: &["preferences", "settings", "options", "config"],
    },
    CommandSpec {
        id: CommandId::OpenDevices,
        title: "Devices",
        icon_name: "computer-symbolic",
        keywords: &["devices", "sync", "server", "pair", "add device", "recovery"],
    },
    CommandSpec {
        id: CommandId::OpenFirstRun,
        title: "Set up keys",
        icon_name: "preferences-desktop-keyboard-shortcuts-symbolic",
        keywords: &["setup", "shortcut", "hotkey", "portal", "first run"],
    },
    CommandSpec {
        id: CommandId::ClearClipboardHistory,
        title: "Clear history",
        icon_name: "user-trash-symbolic",
        keywords: &["clear", "delete", "erase", "wipe", "history"],
    },
    CommandSpec {
        id: CommandId::Quit,
        title: "Quit Yank",
        icon_name: "application-exit-symbolic",
        keywords: &["quit", "exit", "close"],
    },
];

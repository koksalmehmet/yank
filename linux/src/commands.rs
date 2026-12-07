// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CommandId {
    OpenPreferences,
    OpenDevices,
    OpenFirstRun,
    TogglePauseCapture,
    IgnoreNextCopy,
    NewSavedItem,
    CleanLink,
    PasteSeveral,
    CaptureArea,
    GrabText,
    PickColour,
    ClearClipboardHistory,
    Quit,
}

impl CommandId {
    /// Whether this computer can run the command. A command it cannot run is not shown anywhere.
    pub fn is_available(self) -> bool {
        match self {
            Self::GrabText => crate::capture::text_recognition_available(),
            _ => true,
        }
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
        id: CommandId::PasteSeveral,
        title: "Paste several",
        icon_name: "edit-paste-symbolic",
        keywords: &["paste", "several", "multiple", "stack", "sequence", "clips"],
    },
    CommandSpec {
        id: CommandId::CleanLink,
        title: "Clean link",
        icon_name: "insert-link-symbolic",
        keywords: &["link", "clean", "tracking", "utm", "url"],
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
        id: CommandId::PickColour,
        title: "Pick colour",
        icon_name: "color-select-symbolic",
        keywords: &["color", "colour", "eyedropper", "hex", "picker"],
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

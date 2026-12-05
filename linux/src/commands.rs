// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CommandId {
    OpenLauncher,
    OpenClipboard,
    OpenPreferences,
    OpenSyncSettings,
    OpenFirstRun,
    ToggleDarkAppearance,
    TogglePauseCapture,
    IgnoreNextCopy,
    SyncNow,
    NewSnippet,
    ClearClipboardHistory,
    Quit,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PreferencesPageId {
    General,
    Clipboard,
    Launcher,
    Sync,
    About,
}

impl PreferencesPageId {
    pub fn name(self) -> &'static str {
        match self {
            Self::General => "general",
            Self::Clipboard => "clipboard",
            Self::Launcher => "launcher",
            Self::Sync => "sync",
            Self::About => "about",
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            Self::General => "General",
            Self::Clipboard => "Clipboard",
            Self::Launcher => "Launcher",
            Self::Sync => "Sync",
            Self::About => "About",
        }
    }

    pub fn icon_name(self) -> &'static str {
        match self {
            Self::General => "preferences-system-symbolic",
            Self::Clipboard => "edit-paste-symbolic",
            Self::Launcher => "system-search-symbolic",
            Self::Sync => "emblem-synchronizing-symbolic",
            Self::About => "help-about-symbolic",
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct CommandSpec {
    pub id: CommandId,
    pub title: &'static str,
    pub subtitle: &'static str,
    pub icon_name: &'static str,
    pub keywords: &'static [&'static str],
    pub show_in_launcher: bool,
}

pub const COMMAND_CATALOGUE: &[CommandSpec] = &[
    CommandSpec {
        id: CommandId::OpenLauncher,
        title: "Open Yank",
        subtitle: "Launcher",
        icon_name: "system-search-symbolic",
        keywords: &["launcher", "search", "find", "run"],
        show_in_launcher: false,
    },
    CommandSpec {
        id: CommandId::OpenClipboard,
        title: "Clipboard History",
        subtitle: "Paste from history",
        icon_name: "edit-paste-symbolic",
        keywords: &["clipboard", "history", "paste", "clips"],
        show_in_launcher: true,
    },
    CommandSpec {
        id: CommandId::ToggleDarkAppearance,
        title: "Dark appearance",
        subtitle: "Yank setting",
        icon_name: "weather-clear-night-symbolic",
        keywords: &["dark", "light", "theme", "appearance", "night"],
        show_in_launcher: true,
    },
    CommandSpec {
        id: CommandId::TogglePauseCapture,
        title: "Pause clipboard capture",
        subtitle: "Yank command",
        icon_name: "media-playback-pause-symbolic",
        keywords: &["pause", "resume", "capture", "privacy", "clipboard"],
        show_in_launcher: true,
    },
    CommandSpec {
        id: CommandId::IgnoreNextCopy,
        title: "Ignore next copy",
        subtitle: "Yank command",
        icon_name: "action-unavailable-symbolic",
        keywords: &["ignore", "skip", "secret", "password", "copy"],
        show_in_launcher: true,
    },
    CommandSpec {
        id: CommandId::NewSnippet,
        title: "New snippet",
        subtitle: "Snippets",
        icon_name: "document-new-symbolic",
        keywords: &["snippet", "template", "text", "create"],
        show_in_launcher: true,
    },
    CommandSpec {
        id: CommandId::SyncNow,
        title: "Sync now",
        subtitle: "Yank Sync",
        icon_name: "emblem-synchronizing-symbolic",
        keywords: &["sync", "server", "refresh", "inbox"],
        show_in_launcher: true,
    },
    CommandSpec {
        id: CommandId::OpenPreferences,
        title: "Preferences",
        subtitle: "Yank settings",
        icon_name: "emblem-system-symbolic",
        keywords: &["preferences", "settings", "options", "config"],
        show_in_launcher: true,
    },
    CommandSpec {
        id: CommandId::OpenSyncSettings,
        title: "Sync settings",
        subtitle: "Yank settings",
        icon_name: "network-server-symbolic",
        keywords: &["sync", "server", "pair", "device", "recovery", "enrol"],
        show_in_launcher: true,
    },
    CommandSpec {
        id: CommandId::OpenFirstRun,
        title: "Set up keys",
        subtitle: "First run",
        icon_name: "preferences-desktop-keyboard-shortcuts-symbolic",
        keywords: &["setup", "shortcut", "hotkey", "portal", "first run"],
        show_in_launcher: true,
    },
    CommandSpec {
        id: CommandId::ClearClipboardHistory,
        title: "Clear clipboard history",
        subtitle: "Clipboard",
        icon_name: "user-trash-symbolic",
        keywords: &["clear", "delete", "erase", "wipe", "history"],
        show_in_launcher: true,
    },
    CommandSpec {
        id: CommandId::Quit,
        title: "Quit Yank",
        subtitle: "Application",
        icon_name: "application-exit-symbolic",
        keywords: &["quit", "exit", "close"],
        show_in_launcher: true,
    },
];

#[derive(Debug, Clone, Copy)]
pub struct SettingSearchEntry {
    pub id: &'static str,
    pub title: &'static str,
    pub page: PreferencesPageId,
    pub keywords: &'static [&'static str],
    pub toggle_command: Option<CommandId>,
}

pub const SETTING_INDEX: &[SettingSearchEntry] = &[
    SettingSearchEntry {
        id: "launcher-key",
        title: "Yank key",
        page: PreferencesPageId::General,
        keywords: &["key", "shortcut", "hotkey", "launcher", "alt+space", "portal"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "clipboard-key",
        title: "Clipboard key",
        page: PreferencesPageId::General,
        keywords: &["key", "shortcut", "hotkey", "clipboard", "ctrl+shift+v"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "start-at-login",
        title: "Start at login",
        page: PreferencesPageId::General,
        keywords: &["login", "startup", "autostart", "background", "boot"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "tray-icon",
        title: "Show icon in the top bar",
        page: PreferencesPageId::General,
        keywords: &["tray", "status", "indicator", "menu bar", "panel", "top bar"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "appearance",
        title: "Dark appearance",
        page: PreferencesPageId::General,
        keywords: &["dark", "light", "theme", "appearance", "color scheme"],
        toggle_command: Some(CommandId::ToggleDarkAppearance),
    },
    SettingSearchEntry {
        id: "accent",
        title: "Accent colour",
        page: PreferencesPageId::General,
        keywords: &["accent", "color", "amber", "colour", "theme"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "pause-capture",
        title: "Pause clipboard capture",
        page: PreferencesPageId::Clipboard,
        keywords: &["pause", "resume", "capture", "privacy", "clipboard"],
        toggle_command: Some(CommandId::TogglePauseCapture),
    },
    SettingSearchEntry {
        id: "history-limit",
        title: "Keep up to",
        page: PreferencesPageId::Clipboard,
        keywords: &["limit", "count", "clips", "history", "max"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "retention",
        title: "Keep for",
        page: PreferencesPageId::Clipboard,
        keywords: &["retention", "keep", "expire", "days", "history", "limit"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "excluded-apps",
        title: "Excluded apps",
        page: PreferencesPageId::Clipboard,
        keywords: &["password", "secret", "exclude", "ignore", "keepass", "bitwarden", "privacy"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "plain-text",
        title: "Paste plain text by default",
        page: PreferencesPageId::Clipboard,
        keywords: &["plain", "paste", "formatting", "strip", "rich"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "app-sort",
        title: "Sort applications by",
        page: PreferencesPageId::Launcher,
        keywords: &["sort", "apps", "applications", "most used", "recent", "name"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "sources",
        title: "Launcher search sources",
        page: PreferencesPageId::Launcher,
        keywords: &["sources", "files", "clips", "snippets", "applications", "web"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "sync-server",
        title: "Your sync server",
        page: PreferencesPageId::Sync,
        keywords: &["sync", "server", "enrol", "pair", "recovery", "devices", "inbox", "share"],
        toggle_command: None,
    },
    SettingSearchEntry {
        id: "about",
        title: "About Yank",
        page: PreferencesPageId::About,
        keywords: &["about", "version", "license", "release"],
        toggle_command: None,
    },
];

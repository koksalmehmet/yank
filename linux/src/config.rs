// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::sync::crypto::{ID_SIZE, random_bytes};
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;

pub const APP_ID: &str = "app.yank.Yank";
pub const APP_VERSION: &str = env!("CARGO_PKG_VERSION");

const PRIVATE_DIR_MODE: u32 = 0o700;
const PRIVATE_FILE_MODE: u32 = 0o600;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum AppearanceMode {
    System,
    Light,
    Dark,
}

impl AppearanceMode {
    pub fn from_index(idx: u32) -> Self {
        match idx {
            1 => Self::Light,
            2 => Self::Dark,
            _ => Self::System,
        }
    }

    pub fn to_index(self) -> u32 {
        match self {
            Self::System => 0,
            Self::Light => 1,
            Self::Dark => 2,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum AccentChoice {
    Amber,
    #[serde(alias = "coral")]
    Terracotta,
    Rose,
    #[serde(alias = "violet")]
    Plum,
    #[serde(alias = "cobalt")]
    Indigo,
    Teal,
    Forest,
    #[serde(alias = "slate")]
    Graphite,
}

impl AccentChoice {
    pub const ALL: [AccentChoice; 8] = [
        Self::Amber,
        Self::Terracotta,
        Self::Rose,
        Self::Plum,
        Self::Indigo,
        Self::Teal,
        Self::Forest,
        Self::Graphite,
    ];

    pub fn name(self) -> &'static str {
        match self {
            Self::Amber => "Amber",
            Self::Terracotta => "Terracotta",
            Self::Rose => "Rose",
            Self::Plum => "Plum",
            Self::Indigo => "Indigo",
            Self::Teal => "Teal",
            Self::Forest => "Forest",
            Self::Graphite => "Graphite",
        }
    }

    pub fn hex(self) -> &'static str {
        match self {
            Self::Amber => "#FBBF24",
            Self::Terracotta => "#E2683C",
            Self::Rose => "#F43F5E",
            Self::Plum => "#A855F7",
            Self::Indigo => "#6366F1",
            Self::Teal => "#14B8A6",
            Self::Forest => "#22A06B",
            Self::Graphite => "#64748B",
        }
    }

    pub fn light_ink_hex(self) -> &'static str {
        match self {
            Self::Amber => "#826312",
            Self::Terracotta => "#B24A22",
            Self::Rose => "#C02B47",
            Self::Plum => "#8B3FD6",
            Self::Indigo => "#4F46E5",
            Self::Teal => "#0A7066",
            Self::Forest => "#0A7853",
            Self::Graphite => "#5C6A7F",
        }
    }

    pub fn dark_ink_hex(self) -> &'static str {
        match self {
            Self::Amber => "#FBBF24",
            Self::Terracotta => "#F08A5D",
            Self::Rose => "#FB7185",
            Self::Plum => "#C084FC",
            Self::Indigo => "#818CF8",
            Self::Teal => "#2DD4BF",
            Self::Forest => "#34D399",
            Self::Graphite => "#94A3B8",
        }
    }

    pub fn on_accent_hex(self) -> &'static str {
        match self {
            Self::Plum | Self::Indigo => "#000000",
            Self::Graphite => "#FFFFFF",
            _ => "#1A1916",
        }
    }

    pub fn rgb(self) -> (u8, u8, u8) {
        match self {
            Self::Amber => (251, 191, 36),
            Self::Terracotta => (226, 104, 60),
            Self::Rose => (244, 63, 94),
            Self::Plum => (168, 85, 247),
            Self::Indigo => (99, 102, 241),
            Self::Teal => (20, 184, 166),
            Self::Forest => (34, 160, 107),
            Self::Graphite => (100, 116, 139),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum HistoryLimit {
    OneHundred,
    FiveHundred,
    OneThousand,
    NoLimit,
}

impl HistoryLimit {
    pub fn upgraded_default() -> Self {
        Self::NoLimit
    }

    pub fn from_index(idx: u32) -> Self {
        match idx {
            0 => Self::OneHundred,
            1 => Self::FiveHundred,
            2 => Self::OneThousand,
            _ => Self::NoLimit,
        }
    }

    pub fn to_index(self) -> u32 {
        match self {
            Self::OneHundred => 0,
            Self::FiveHundred => 1,
            Self::OneThousand => 2,
            Self::NoLimit => 3,
        }
    }

    pub fn max_clips(self) -> Option<usize> {
        match self {
            Self::OneHundred => Some(100),
            Self::FiveHundred => Some(500),
            Self::OneThousand => Some(1000),
            Self::NoLimit => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum RetentionDays {
    Seven,
    Thirty,
    Ninety,
    Forever,
}

impl RetentionDays {
    pub fn from_index(idx: u32) -> Self {
        match idx {
            0 => Self::Seven,
            1 => Self::Thirty,
            2 => Self::Ninety,
            _ => Self::Forever,
        }
    }

    pub fn to_index(self) -> u32 {
        match self {
            Self::Seven => 0,
            Self::Thirty => 1,
            Self::Ninety => 2,
            Self::Forever => 3,
        }
    }

    pub fn max_age_millis(self) -> Option<i64> {
        const DAY_MS: i64 = 24 * 60 * 60 * 1000;
        match self {
            Self::Seven => Some(7 * DAY_MS),
            Self::Thirty => Some(30 * DAY_MS),
            Self::Ninety => Some(90 * DAY_MS),
            Self::Forever => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum AppSortOrder {
    MostUsed,
    RecentlyUsed,
    Name,
}

impl AppSortOrder {
    pub fn from_index(idx: u32) -> Self {
        match idx {
            1 => Self::RecentlyUsed,
            2 => Self::Name,
            _ => Self::MostUsed,
        }
    }

    pub fn to_index(self) -> u32 {
        match self {
            Self::MostUsed => 0,
            Self::RecentlyUsed => 1,
            Self::Name => 2,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum SyncMode {
    Off,
    SelfHosted,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub first_run_completed: bool,
    pub launcher_shortcut: String,
    pub clipboard_shortcut: String,
    pub start_at_login: bool,
    pub show_tray_icon: bool,
    pub appearance: AppearanceMode,
    pub accent: AccentChoice,
    pub capture_paused: bool,
    #[serde(default = "HistoryLimit::upgraded_default")]
    pub history_limit: HistoryLimit,
    pub retention: RetentionDays,
    pub excluded_apps: Vec<String>,
    pub ignore_short_copies: bool,
    pub paste_plain_by_default: bool,
    pub remember_source: bool,
    pub search_apps: bool,
    pub search_files: bool,
    pub search_clips: bool,
    pub search_snippets: bool,
    pub app_sort: AppSortOrder,
    pub web_search_url: String,
    pub sync_mode: SyncMode,
    pub sync_server_address: String,
    pub web_client_address: String,
    pub sync_account_id_hex: String,
    pub device_id_hex: String,
    pub device_name: String,
    #[serde(default)]
    pub pending_account_creation: bool,
    #[serde(default)]
    pub pending_setup: bool,
    #[serde(default)]
    pub sync_stopped: String,
    #[serde(default)]
    pub sync_successor: String,
    /// Set when an existing settings file cannot be read. A later save must not replace it.
    #[serde(skip, default)]
    persist_blocked: bool,
}

impl Default for Settings {
    fn default() -> Self {
        let device_id = random_bytes::<ID_SIZE>();
        let hostname = fs::read_to_string("/etc/hostname")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "Linux".to_string());
        Self {
            first_run_completed: false,
            launcher_shortcut: "Alt+Space".to_string(),
            clipboard_shortcut: "Ctrl+Shift+V".to_string(),
            start_at_login: true,
            show_tray_icon: true,
            appearance: AppearanceMode::System,
            accent: AccentChoice::Amber,
            capture_paused: false,
            history_limit: HistoryLimit::FiveHundred,
            retention: RetentionDays::Thirty,
            excluded_apps: vec![
                "org.keepassxc.KeePassXC".to_string(),
                "com.bitwarden.desktop".to_string(),
                "1password".to_string(),
            ],
            ignore_short_copies: false,
            paste_plain_by_default: false,
            remember_source: true,
            search_apps: true,
            search_files: true,
            search_clips: true,
            search_snippets: true,
            app_sort: AppSortOrder::MostUsed,
            web_search_url: "https://duckduckgo.com/?q=%s".to_string(),
            sync_mode: SyncMode::Off,
            sync_server_address: String::new(),
            web_client_address: String::new(),
            sync_account_id_hex: String::new(),
            device_id_hex: hex::encode(device_id),
            device_name: hostname,
            pending_account_creation: false,
            pending_setup: false,
            sync_stopped: String::new(),
            sync_successor: String::new(),
            persist_blocked: false,
        }
    }
}

impl Settings {
    fn blocked_default() -> Self {
        Self {
            history_limit: HistoryLimit::NoLimit,
            persist_blocked: true,
            ..Self::default()
        }
    }
}

impl Settings {
    pub fn device_id(&self) -> [u8; ID_SIZE] {
        hex::decode(&self.device_id_hex)
            .ok()
            .and_then(|v| v.try_into().ok())
            .unwrap_or_else(random_bytes::<ID_SIZE>)
    }
}

pub fn config_dir() -> PathBuf {
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            std::env::var_os("HOME")
                .map(|h| PathBuf::from(h).join(".config"))
                .unwrap_or_else(|| PathBuf::from("/tmp"))
        });
    base.join("yank")
}

pub fn data_dir() -> PathBuf {
    let base = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            std::env::var_os("HOME")
                .map(|h| PathBuf::from(h).join(".local/share"))
                .unwrap_or_else(|| PathBuf::from("/tmp"))
        });
    base.join("yank")
}

pub fn settings_path() -> PathBuf {
    config_dir().join("settings.json")
}

pub fn database_path() -> PathBuf {
    data_dir().join("yank.db")
}

pub fn ensure_private_dir(path: &Path) -> Result<(), std::io::Error> {
    fs::create_dir_all(path)?;
    #[cfg(unix)]
    {
        fs::set_permissions(path, fs::Permissions::from_mode(PRIVATE_DIR_MODE))?;
    }
    Ok(())
}

pub fn set_private_file_permissions(path: &Path) -> Result<(), std::io::Error> {
    #[cfg(unix)]
    {
        if path.exists() {
            fs::set_permissions(path, fs::Permissions::from_mode(PRIVATE_FILE_MODE))?;
        }
    }
    Ok(())
}

pub fn load_settings() -> Settings {
    let path = settings_path();
    if let Some(parent) = path.parent()
        && parent.exists()
        && let Err(err) = ensure_private_dir(parent)
    {
        eprintln!("yank: could not restrict the settings directory: {err}");
    }
    if let Err(err) = set_private_file_permissions(&path) {
        eprintln!("yank: could not restrict settings.json: {err}");
    }
    match fs::read_to_string(&path) {
        Ok(raw) => match serde_json::from_str(&raw) {
            Ok(settings) => settings,
            Err(err) => {
                eprintln!(
                    "yank: settings.json could not be parsed ({err}); leaving the file unchanged"
                );
                Settings::blocked_default()
            }
        },
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            let mut settings = Settings::default();
            if database_path().exists() {
                settings.history_limit = HistoryLimit::NoLimit;
            }
            settings
        }
        Err(err) => {
            eprintln!("yank: could not read settings.json ({err}); leaving the file unchanged");
            Settings::blocked_default()
        }
    }
}

pub fn save_settings(settings: &Settings) -> Result<(), std::io::Error> {
    if settings.persist_blocked {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "settings.json could not be read; refusing to replace it",
        ));
    }
    let path = settings_path();
    if let Some(parent) = path.parent() {
        ensure_private_dir(parent)?;
    }
    if existing_settings_unreadable(&path) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "settings.json could not be read; refusing to replace it",
        ));
    }
    let json = serde_json::to_string_pretty(settings)
        .map_err(|err| std::io::Error::new(std::io::ErrorKind::InvalidData, err))?;
    write_settings_atomic(&path, json.as_bytes())
}

fn existing_settings_unreadable(path: &Path) -> bool {
    match fs::read_to_string(path) {
        Ok(raw) => serde_json::from_str::<Settings>(&raw).is_err(),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => false,
        Err(err) => {
            eprintln!("yank: could not read settings.json before saving ({err})");
            true
        }
    }
}

fn write_settings_atomic(path: &Path, bytes: &[u8]) -> Result<(), std::io::Error> {
    let parent = path.parent().ok_or_else(|| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "settings path has no directory",
        )
    })?;
    let mut tmp_name = std::ffi::OsString::from(".");
    if let Some(name) = path.file_name() {
        tmp_name.push(name);
    }
    tmp_name.push(format!(".{}.tmp", std::process::id()));
    let tmp_path = parent.join(tmp_name);
    let write_result = write_settings_temp(&tmp_path, path, parent, bytes);
    if write_result.is_err()
        && let Err(err) = fs::remove_file(&tmp_path)
        && err.kind() != std::io::ErrorKind::NotFound
    {
        eprintln!(
            "yank: could not remove temporary settings file {}: {err}",
            tmp_path.display()
        );
    }
    write_result
}

fn write_settings_temp(
    tmp_path: &Path,
    path: &Path,
    parent: &Path,
    bytes: &[u8],
) -> Result<(), std::io::Error> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let mut file = fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .mode(PRIVATE_FILE_MODE)
            .open(tmp_path)?;
        file.write_all(bytes)?;
        file.sync_all()?;
    }
    #[cfg(not(unix))]
    {
        let mut file = fs::OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(tmp_path)?;
        file.write_all(bytes)?;
        file.sync_all()?;
    }
    fs::rename(tmp_path, path)?;
    let dir = fs::File::open(parent)?;
    dir.sync_all()?;
    set_private_file_permissions(path)?;
    Ok(())
}

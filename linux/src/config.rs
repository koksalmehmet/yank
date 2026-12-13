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
pub const DEFAULT_PANEL_SHORTCUT: &str = "Super+V";
/// The command line that opens the panel, for a key set up in system settings.
pub const PANEL_COMMAND: &str = "yank --panel";
const LEGACY_LAUNCHER_SHORTCUT: &str = "Alt+Space";
const PRIVATE_DIR_MODE: u32 = 0o700;
const PRIVATE_FILE_MODE: u32 = 0o600;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum RetentionDays {
    Seven,
    Thirty,
    Ninety,
    Year,
    Forever,
}

impl RetentionDays {
    pub const ALL: [RetentionDays; 5] = [
        Self::Seven,
        Self::Thirty,
        Self::Ninety,
        Self::Year,
        Self::Forever,
    ];

    pub fn from_index(idx: u32) -> Self {
        Self::ALL.get(idx as usize).copied().unwrap_or(Self::Forever)
    }

    pub fn to_index(self) -> u32 {
        Self::ALL
            .iter()
            .position(|choice| *choice == self)
            .unwrap_or(Self::ALL.len() - 1) as u32
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Seven => "1 week",
            Self::Thirty => "1 month",
            Self::Ninety => "3 months",
            Self::Year => "1 year",
            Self::Forever => "Forever",
        }
    }

    /// The window in days; zero keeps clips until they are deleted.
    pub fn days(self) -> u32 {
        match self {
            Self::Seven => 7,
            Self::Thirty => 30,
            Self::Ninety => 90,
            Self::Year => 365,
            Self::Forever => 0,
        }
    }

    pub fn from_days(days: u32) -> Option<Self> {
        Self::ALL.into_iter().find(|choice| choice.days() == days)
    }

    /// The shortest choice that keeps at least the window another device or an older build synced.
    pub fn from_minutes(minutes: i64) -> Self {
        const MINUTES_PER_DAY: i64 = 24 * 60;
        if minutes <= 0 {
            return Self::Forever;
        }
        Self::ALL
            .into_iter()
            .find(|choice| choice.days() > 0 && i64::from(choice.days()) * MINUTES_PER_DAY >= minutes)
            .unwrap_or(Self::Forever)
    }

    pub fn max_age_millis(self) -> Option<i64> {
        const DAY_MS: i64 = 24 * 60 * 60 * 1000;
        match self {
            Self::Seven => Some(7 * DAY_MS),
            Self::Thirty => Some(30 * DAY_MS),
            Self::Ninety => Some(90 * DAY_MS),
            Self::Year => Some(365 * DAY_MS),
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum SyncMode {
    Off,
    SelfHosted,
}

/// The step of coming back that the digest last showed for one saved item, and the day it showed it.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ResurfacedShown {
    pub stage: u8,
    pub day: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub first_run_completed: bool,
    #[serde(alias = "launcher_shortcut")]
    pub panel_shortcut: String,
    #[serde(default)]
    pub shortcut_migrated: bool,
    pub start_at_login: bool,
    pub show_tray_icon: bool,
    pub capture_paused: bool,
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
    pub sync_providers: std::collections::BTreeMap<String, crate::sync::private::SyncProvider>,
    pub cloudflare_client_id: Option<String>,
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
    /// Keep working with the lid closed while an agent runs, on power.
    pub keep_awake_lid_closed: bool,
    /// Tell the person's phones when the agent's work ends or stalls.
    pub keep_awake_tell_phone: bool,
    /// Programs to watch besides the known agents, by file name.
    pub keep_awake_programs: Vec<String>,
    /// The agent Yank may ask: `claude`, `codex`, or empty for none.
    pub ai_agent: String,
    /// The login shell's search path, found once, so an agent that needs `node` finds it.
    pub agent_search_path: String,
    /// Where each agent's command is, by program name, found once through the login shell.
    pub agent_executables: std::collections::BTreeMap<String, String>,
    /// The folder the last hand-off to an agent started in.
    pub hand_off_folder: String,
    /// Whether this computer types what a paired phone sends it. Off until the person turns it on, and never synced.
    pub phones_may_type: bool,
    /// What the RemoteDesktop portal gave for typing, so that it does not ask again.
    pub typing_restore_token: String,
    pub speech_provider_on: bool,
    pub speech_provider_address: String,
    pub speech_provider_model: String,
    /// The day, as year-month-day, the digest last came, so that it comes once a day. Never synced.
    pub last_digest_day: String,
    /// The latest "come back to this" step the daily digest showed for each saved item, by its id, and the day.
    /// Never synced.
    pub resurfaced_shown: std::collections::BTreeMap<String, ResurfacedShown>,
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
            panel_shortcut: DEFAULT_PANEL_SHORTCUT.to_string(),
            shortcut_migrated: true,
            start_at_login: true,
            show_tray_icon: true,
            capture_paused: false,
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
            sync_providers: Default::default(),
            cloudflare_client_id: None,
            web_client_address: String::new(),
            sync_account_id_hex: String::new(),
            device_id_hex: hex::encode(device_id),
            device_name: hostname,
            pending_account_creation: false,
            pending_setup: false,
            sync_stopped: String::new(),
            keep_awake_lid_closed: false,
            keep_awake_tell_phone: true,
            keep_awake_programs: Vec::new(),
            ai_agent: String::new(),
            agent_search_path: String::new(),
            agent_executables: std::collections::BTreeMap::new(),
            hand_off_folder: String::new(),
            phones_may_type: false,
            typing_restore_token: String::new(),
            speech_provider_on: false,
            speech_provider_address: String::new(),
            speech_provider_model: crate::provider::DEFAULT_SPEECH_MODEL.to_string(),
            last_digest_day: String::new(),
            resurfaced_shown: std::collections::BTreeMap::new(),
            persist_blocked: false,
        }
    }
}

impl Settings {
    fn blocked_default() -> Self {
        Self {
            persist_blocked: true,
            ..Self::default()
        }
    }
}

impl Settings {
    pub fn sync_provider(&self, normalized_server: &str) -> crate::sync::private::SyncProvider {
        self.sync_providers.get(normalized_server).copied().unwrap_or_default()
    }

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
        Ok(raw) => match serde_json::from_str::<Settings>(&raw) {
            Ok(settings) => migrate_settings(settings),
            Err(err) => {
                eprintln!(
                    "yank: settings.json could not be parsed ({err}); leaving the file unchanged"
                );
                Settings::blocked_default()
            }
        },
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Settings::default(),
        Err(err) => {
            eprintln!("yank: could not read settings.json ({err}); leaving the file unchanged");
            Settings::blocked_default()
        }
    }
}

/// Moves settings written by earlier versions onto the single panel key.
fn migrate_settings(mut settings: Settings) -> Settings {
    if !settings.shortcut_migrated {
        if settings.panel_shortcut == LEGACY_LAUNCHER_SHORTCUT {
            settings.panel_shortcut = DEFAULT_PANEL_SHORTCUT.to_string();
        }
        settings.shortcut_migrated = true;
    }
    settings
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

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::commands::{COMMAND_CATALOGUE, CommandId};
use crate::config::Settings;
use crate::window_layout::Placement;
use ashpd::desktop::background::Background;
use ashpd::desktop::global_shortcuts::{GlobalShortcuts, NewShortcut};
use futures_util::StreamExt;
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use zbus::{Connection, interface};

pub const SHORTCUT_ID_PANEL: &str = "yank-panel";
pub const SHORTCUT_ID_SAVE: &str = "yank-save";
const SAVE_SHORTCUT_TRIGGER: &str = "CTRL+ALT+s";
const COMMAND_SHORTCUT_PREFIX: &str = "yank-command-";

/// The keys Yank offers its commands, in the same places as on the Mac. The desktop may give another key or none.
pub const COMMAND_SHORTCUTS: [(CommandId, &str); 19] = [
    (CommandId::PastePlainText, "CTRL+ALT+SHIFT+v"),
    (CommandId::PasteLastDictation, "CTRL+ALT+SHIFT+d"),
    (CommandId::Layout(Placement::LeftHalf), "CTRL+ALT+Left"),
    (CommandId::Layout(Placement::RightHalf), "CTRL+ALT+Right"),
    (CommandId::Layout(Placement::TopHalf), "CTRL+ALT+Up"),
    (CommandId::Layout(Placement::BottomHalf), "CTRL+ALT+Down"),
    (CommandId::Layout(Placement::TopLeft), "CTRL+ALT+u"),
    (CommandId::Layout(Placement::TopRight), "CTRL+ALT+i"),
    (CommandId::Layout(Placement::BottomLeft), "CTRL+ALT+j"),
    (CommandId::Layout(Placement::BottomRight), "CTRL+ALT+k"),
    (CommandId::Layout(Placement::LeftThird), "CTRL+ALT+d"),
    (CommandId::Layout(Placement::CentreThird), "CTRL+ALT+f"),
    (CommandId::Layout(Placement::RightThird), "CTRL+ALT+g"),
    (CommandId::Layout(Placement::LeftTwoThirds), "CTRL+ALT+e"),
    (CommandId::Layout(Placement::RightTwoThirds), "CTRL+ALT+t"),
    (CommandId::Layout(Placement::Maximise), "CTRL+ALT+Return"),
    (CommandId::Layout(Placement::Centre), "CTRL+ALT+c"),
    (CommandId::Layout(Placement::NextDisplay), "CTRL+ALT+n"),
    (CommandId::RestoreWindow, "CTRL+ALT+BackSpace"),
];

/// The id the desktop's shortcut list knows a command's key by.
pub fn command_shortcut_id(command: CommandId) -> String {
    format!("{COMMAND_SHORTCUT_PREFIX}{}", command.id())
}

/// The command a shortcut id stands for, when it is the id of one of the command keys.
pub fn command_for_shortcut(shortcut_id: &str) -> Option<CommandId> {
    let name = shortcut_id.strip_prefix(COMMAND_SHORTCUT_PREFIX)?;
    COMMAND_SHORTCUTS
        .iter()
        .map(|(command, _)| *command)
        .find(|command| command.id() == name)
}

/// The commands with a key that this computer can run, so that a key is not asked for one that is not offered.
pub fn available_command_shortcuts(settings: &Settings) -> Vec<CommandId> {
    COMMAND_SHORTCUTS
        .iter()
        .map(|(command, _)| *command)
        .filter(|command| command.is_available(settings))
        .collect()
}
const SNI_WATCHER_BUS: &str = "org.kde.StatusNotifierWatcher";
const SNI_WATCHER_PATH: &str = "/StatusNotifierWatcher";
const SNI_WATCHER_IFACE: &str = "org.kde.StatusNotifierWatcher";
const SNI_ITEM_PATH: &str = "/StatusNotifierItem";

#[derive(Debug, Clone)]
pub enum PortalShortcutsStatus {
    Checking,
    /// The keys the system gave each shortcut, by the shortcut's id. A shortcut it gave none is missing.
    Ready { triggers: HashMap<String, String> },
    Unavailable,
}

impl PortalShortcutsStatus {
    pub fn trigger(&self, shortcut_id: &str) -> Option<&str> {
        match self {
            Self::Ready { triggers } => triggers.get(shortcut_id).map(String::as_str),
            _ => None,
        }
    }

    pub fn panel_trigger(&self) -> Option<&str> {
        self.trigger(SHORTCUT_ID_PANEL)
    }
}

#[derive(Debug, Clone)]
pub enum PortalEvent {
    ShortcutActivated(String),
    ShortcutDeactivated(String),
    ShortcutsStatus(PortalShortcutsStatus),
    BackgroundStatus(Result<bool, String>),
    TrayActivate,
    TrayTogglePause,
}

pub async fn init_portals(
    panel_pref: String,
    commands: Vec<CommandId>,
    autostart: bool,
    show_tray: bool,
    tx: tokio::sync::mpsc::UnboundedSender<PortalEvent>,
) {
    let bg_tx = tx.clone();
    tokio::spawn(async move {
        let result = request_background_portal(autostart).await;
        let _ = bg_tx.send(PortalEvent::BackgroundStatus(result));
    });

    if show_tray {
        let tray_tx = tx.clone();
        tokio::spawn(async move {
            let _ = start_status_notifier_item(tray_tx).await;
        });
    }

    let sc_tx = tx.clone();
    tokio::spawn(async move {
        run_global_shortcuts(panel_pref, commands, sc_tx).await;
    });
}

pub async fn bind_global_shortcuts(
    panel_pref: String,
    commands: Vec<CommandId>,
    tx: tokio::sync::mpsc::UnboundedSender<PortalEvent>,
) {
    run_global_shortcuts(panel_pref, commands, tx).await;
}

pub async fn request_background_portal(autostart: bool) -> Result<bool, String> {
    let request = Background::request()
        .reason("Keep Yank running to capture clipboard history and respond to global shortcuts.")
        .auto_start(autostart)
        .command(["yank", "--background"])
        .send()
        .await
        .map_err(|err| err.to_string())?;
    let response = request.response().map_err(|err| err.to_string())?;
    Ok(response.run_in_background())
}

async fn run_global_shortcuts(
    panel_pref: String,
    commands: Vec<CommandId>,
    tx: tokio::sync::mpsc::UnboundedSender<PortalEvent>,
) {
    let Ok(proxy) = GlobalShortcuts::new().await else {
        let _ = tx.send(PortalEvent::ShortcutsStatus(
            PortalShortcutsStatus::Unavailable,
        ));
        return;
    };

    let Ok(session) = proxy.create_session(Default::default()).await else {
        let _ = tx.send(PortalEvent::ShortcutsStatus(
            PortalShortcutsStatus::Unavailable,
        ));
        return;
    };

    let panel_xdg = to_xdg_trigger(&panel_pref);
    let mut shortcuts = vec![
        NewShortcut::new(SHORTCUT_ID_PANEL, "Open Yank").preferred_trigger(Some(panel_xdg.as_str())),
        NewShortcut::new(SHORTCUT_ID_SAVE, "Save to Yank").preferred_trigger(Some(SAVE_SHORTCUT_TRIGGER)),
    ];
    for (command, trigger) in COMMAND_SHORTCUTS {
        if !commands.contains(&command) {
            continue;
        }
        let Some(spec) = COMMAND_CATALOGUE.iter().find(|spec| spec.id == command) else {
            continue;
        };
        shortcuts.push(NewShortcut::new(command_shortcut_id(command), spec.title).preferred_trigger(Some(trigger)));
    }

    match proxy
        .bind_shortcuts(&session, &shortcuts, None, Default::default())
        .await
    {
        Ok(req) => match req.response() {
            Ok(bound) => {
                let triggers: HashMap<String, String> = bound
                    .shortcuts()
                    .iter()
                    .map(|sc| (sc.id().to_string(), sc.trigger_description().trim().to_string()))
                    .filter(|(_, description)| !description.is_empty())
                    .collect();
                let _ = tx.send(PortalEvent::ShortcutsStatus(PortalShortcutsStatus::Ready { triggers }));
            }
            Err(_) => {
                let _ = tx.send(PortalEvent::ShortcutsStatus(
                    PortalShortcutsStatus::Unavailable,
                ));
                return;
            }
        },
        Err(_) => {
            let _ = tx.send(PortalEvent::ShortcutsStatus(
                PortalShortcutsStatus::Unavailable,
            ));
            return;
        }
    }

    let (Ok(mut activated), Ok(mut deactivated)) =
        (proxy.receive_activated().await, proxy.receive_deactivated().await)
    else {
        return;
    };
    loop {
        tokio::select! {
            Some(pressed) = activated.next() => {
                let _ = tx.send(PortalEvent::ShortcutActivated(pressed.shortcut_id().to_string()));
            }
            Some(released) = deactivated.next() => {
                let _ = tx.send(PortalEvent::ShortcutDeactivated(released.shortcut_id().to_string()));
            }
            else => break,
        }
    }
}

/// Encodes human-readable shortcuts into XDG Shortcuts Specification format (e.g. `ALT+space`, `CTRL+SHIFT+v`).
fn to_xdg_trigger(human: &str) -> String {
    let mut parts: Vec<String> = Vec::new();
    for raw in human.split('+') {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let token = match trimmed.to_ascii_lowercase().as_str() {
            "ctrl" | "control" => "CTRL".to_string(),
            "alt" => "ALT".to_string(),
            "shift" => "SHIFT".to_string(),
            "super" | "meta" | "win" | "logo" => "LOGO".to_string(),
            "space" => "space".to_string(),
            "return" | "enter" => "Return".to_string(),
            "esc" | "escape" => "Escape".to_string(),
            "tab" => "Tab".to_string(),
            other => other.to_string(),
        };
        parts.push(token);
    }
    parts.join("+")
}

struct YankStatusNotifier {
    tx: tokio::sync::mpsc::UnboundedSender<PortalEvent>,
    status: Arc<Mutex<String>>,
}

#[interface(name = "org.kde.StatusNotifierItem")]
impl YankStatusNotifier {
    #[zbus(property)]
    fn category(&self) -> &str {
        "ApplicationStatus"
    }

    #[zbus(property)]
    fn id(&self) -> &str {
        "app.yank.Yank"
    }

    #[zbus(property)]
    fn title(&self) -> &str {
        "Yank"
    }

    #[zbus(property)]
    fn status(&self) -> String {
        self.status
            .lock()
            .map(|s| s.clone())
            .unwrap_or_else(|_| "Active".to_string())
    }

    #[zbus(property)]
    fn icon_name(&self) -> &str {
        "app.yank.Yank-symbolic"
    }

    #[zbus(property)]
    fn item_is_menu(&self) -> bool {
        false
    }

    fn activate(&self, _x: i32, _y: i32) {
        let _ = self.tx.send(PortalEvent::TrayActivate);
    }

    fn secondary_activate(&self, _x: i32, _y: i32) {
        let _ = self.tx.send(PortalEvent::TrayTogglePause);
    }

    fn context_menu(&self, _x: i32, _y: i32) {
        let _ = self.tx.send(PortalEvent::TrayActivate);
    }

    fn scroll(&self, _delta: i32, _orientation: &str) {}
}

async fn start_status_notifier_item(tx: tokio::sync::mpsc::UnboundedSender<PortalEvent>) -> bool {
    let Ok(conn) = Connection::session().await else {
        return false;
    };
    let Ok(dbus_proxy) = zbus::fdo::DBusProxy::new(&conn).await else {
        return false;
    };
    let watcher_exists = dbus_proxy
        .name_has_owner(SNI_WATCHER_BUS.try_into().unwrap_or_else(|_| unreachable!()))
        .await
        .unwrap_or(false);
    if !watcher_exists {
        return false;
    }

    let item = YankStatusNotifier {
        tx,
        status: Arc::new(Mutex::new("Active".to_string())),
    };
    if conn.object_server().at(SNI_ITEM_PATH, item).await.is_err() {
        return false;
    }
    let service_name = format!("org.kde.StatusNotifierItem-{}-1", std::process::id());
    let Ok(well_known) = zbus::names::WellKnownName::try_from(service_name.as_str()) else {
        return false;
    };
    if conn.request_name(well_known).await.is_err() {
        return false;
    }

    let watcher = match zbus::Proxy::new(
        &conn,
        SNI_WATCHER_BUS,
        SNI_WATCHER_PATH,
        SNI_WATCHER_IFACE,
    )
    .await
    {
        Ok(p) => p,
        Err(_) => return false,
    };
    let registered = watcher
        .call::<_, _, ()>("RegisterStatusNotifierItem", &(service_name.as_str(),))
        .await
        .is_ok();
    if !registered {
        return false;
    }

    // Keep the D-Bus connection alive for the lifetime of the application.
    let _keep_alive = conn;
    std::future::pending::<()>().await;
    true
}

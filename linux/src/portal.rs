// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use ashpd::desktop::background::Background;
use ashpd::desktop::global_shortcuts::{GlobalShortcuts, NewShortcut};
use futures_util::StreamExt;
use std::sync::{Arc, Mutex};
use zbus::{Connection, interface};

pub const SHORTCUT_ID_LAUNCHER: &str = "yank-launcher";
pub const SHORTCUT_ID_CLIPBOARD: &str = "yank-clipboard";
const SNI_WATCHER_BUS: &str = "org.kde.StatusNotifierWatcher";
const SNI_WATCHER_PATH: &str = "/StatusNotifierWatcher";
const SNI_WATCHER_IFACE: &str = "org.kde.StatusNotifierWatcher";
const SNI_ITEM_PATH: &str = "/StatusNotifierItem";

#[derive(Debug, Clone)]
pub enum PortalShortcutsStatus {
    Checking,
    Ready {
        launcher_trigger: Option<String>,
        clipboard_trigger: Option<String>,
    },
    Unavailable,
}

impl PortalShortcutsStatus {
    pub fn launcher_trigger(&self) -> Option<&str> {
        match self {
            Self::Ready {
                launcher_trigger, ..
            } => launcher_trigger.as_deref(),
            _ => None,
        }
    }

    pub fn clipboard_trigger(&self) -> Option<&str> {
        match self {
            Self::Ready {
                clipboard_trigger, ..
            } => clipboard_trigger.as_deref(),
            _ => None,
        }
    }
}

#[derive(Debug, Clone)]
pub enum PortalEvent {
    ShortcutActivated(String),
    ShortcutsStatus(PortalShortcutsStatus),
    BackgroundStatus(Result<bool, String>),
    TrayActivate,
    TrayTogglePause,
}

pub async fn init_portals(
    launcher_pref: String,
    clipboard_pref: String,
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
        run_global_shortcuts(launcher_pref, clipboard_pref, sc_tx).await;
    });
}

pub async fn bind_global_shortcuts(
    launcher_pref: String,
    clipboard_pref: String,
    tx: tokio::sync::mpsc::UnboundedSender<PortalEvent>,
) {
    run_global_shortcuts(launcher_pref, clipboard_pref, tx).await;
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
    launcher_pref: String,
    clipboard_pref: String,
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

    let launcher_xdg = to_xdg_trigger(&launcher_pref);
    let clipboard_xdg = to_xdg_trigger(&clipboard_pref);
    let shortcuts = [
        NewShortcut::new(SHORTCUT_ID_LAUNCHER, "Open Yank launcher")
            .preferred_trigger(Some(launcher_xdg.as_str())),
        NewShortcut::new(SHORTCUT_ID_CLIPBOARD, "Open Clipboard History")
            .preferred_trigger(Some(clipboard_xdg.as_str())),
    ];

    match proxy
        .bind_shortcuts(&session, &shortcuts, None, Default::default())
        .await
    {
        Ok(req) => match req.response() {
            Ok(bound) => {
                let mut launcher_trigger = None;
                let mut clipboard_trigger = None;
                for sc in bound.shortcuts() {
                    let desc = sc.trigger_description().trim();
                    if desc.is_empty() {
                        continue;
                    }
                    if sc.id() == SHORTCUT_ID_LAUNCHER {
                        launcher_trigger = Some(desc.to_string());
                    } else if sc.id() == SHORTCUT_ID_CLIPBOARD {
                        clipboard_trigger = Some(desc.to_string());
                    }
                }
                let _ = tx.send(PortalEvent::ShortcutsStatus(PortalShortcutsStatus::Ready {
                    launcher_trigger,
                    clipboard_trigger,
                }));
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

    if let Ok(mut stream) = proxy.receive_activated().await {
        while let Some(activated) = stream.next().await {
            let _ = tx.send(PortalEvent::ShortcutActivated(
                activated.shortcut_id().to_string(),
            ));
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

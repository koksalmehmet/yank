// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::capture::{self, Captured};
use crate::clipboard::{CleanLinkOutcome, ClipboardMonitor};
use crate::commands::{CommandId, PreferencesPageId};
use crate::keep_awake;
use crate::sync::notices::{Notice, NoticeEntry, TYPE_KEEP_AWAKE};
use crate::sync::saved::FileOrigin;
use crate::window_layout::{self, Placement, Rect};
use crate::config::{
    APP_ID, RetentionDays, Settings, SyncMode, database_path, load_settings, save_settings,
};
use crate::portal::{
    PortalEvent, PortalShortcutsStatus, SHORTCUT_ID_PANEL, SHORTCUT_ID_SAVE, available_command_shortcuts,
    bind_global_shortcuts, command_for_shortcut, init_portals, request_background_portal,
};
use crate::storage::{ClipItem, SnippetItem, Storage, now_millis};
use crate::sync::{
    EmailKeys, PairingJoin, SyncError, SyncSession, SyncedDevice,
    crypto::{
        ID_SIZE, PairingHello, PairingOffer, SEED_SIZE, derive_account_keys, encode_recovery_key,
        is_pairing2, normalize_server_address, random_bytes, recovery_handle_matches,
    },
    links::{InviteLink, PairingLink},
    client::{OUT_OF_SPACE_MESSAGE, SyncClient},
    private::{self, SyncProvider},
    models::{InboxToken, SHARE_LINK_DAYS, ServerDeviceList, ServerInfo},
    now_unix_seconds, secret_store,
};
use crate::theme::{apply_theme, install_theme_watchers};
use crate::ui::{
    SettingsDialogExt, first_run::FirstRunWindow, panel::PanelWindow, preferences::present_preferences,
};
use gtk4::gio;
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::future::Future;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::time::{Duration, Instant};

mod ask;
mod awake;
mod clipboard_commands;
mod hand_off;
mod library;
mod library_ai;
mod daily_digest;
mod meetings;
mod read_aloud;
mod voice;

const SYNC_POLL_WAIT_SECONDS: u64 = 20;
const SYNC_RECONNECT_BACKOFF_SECONDS: u64 = 5;
const PAIRING_POLL_INTERVAL_SECONDS: u64 = 2;
const KEY_CHAIN_CHECK_SECONDS: u64 = 60;
/// The value of `sync_stopped` once the server no longer knows the account.
const ACCOUNT_GONE: &str = "gone";
/// The value of `sync_stopped` while sync is being turned off, so a quit before it ends finishes it at the next start.
const TURNING_OFF: &str = "turning-off";
const NOT_CONNECTED_MESSAGE: &str = "Connect to a sync server first";
const CONNECTING_STOPPED: &str = "Connecting stopped. Try again.";
const PRUNE_MIN_DELAY_MS: u64 = 1_000;
const CLIP_DELETE_RETRY_DELAY: Duration = Duration::from_secs(1);
const PRUNE_MAX_DELAY_MS: u64 = 3_600_000;
const KEEP_AWAKE_NOTIFICATION_ID: &str = "keep-awake";
/// The desktop notification that says what a command did. A newer one replaces it.
const RESULT_NOTIFICATION_ID: &str = "result";
const MILLISECONDS_PER_MINUTE: f64 = 60_000.0;
const SECONDS_PER_MINUTE: u64 = 60;
/// A little under the day the protocol allows, so a phone with a slow clock still accepts the alert.
const PHONE_ALERT_LIFETIME_SECONDS: u64 = 23 * 60 * 60;
const CAPTURE_SOURCE: &str = "Screen capture";
const GRAB_TEXT_SOURCE: &str = "Grab text";
const PICK_COLOUR_SOURCE: &str = "Colour picker";
const READ_QR_SOURCE: &str = "QR code";
const CAPTURE_NOT_KEPT: &str = "Could not keep the capture";
const PASTE_SEVERAL_HINT: &str = "Mark clips with Ctrl+Space, then press Enter";
const SAVE_DIALOG_WIDTH: i32 = 440;
const SAVE_DIALOG_TEXT_HEIGHT: i32 = 120;

#[derive(Debug, Clone)]
pub enum SyncPersistence {
    Durable,
    SessionOnly(String),
}

#[derive(Debug, Clone)]
pub enum AddDeviceProgress {
    WaitingForDevice,
    NoMatchYet,
    Paired(SyncedDevice),
    Failed(String),
}

/// How a device that is joining an account with a code is doing.
#[derive(Debug, Clone)]
pub enum JoinStep {
    /// Pairing 1: type this code on the device that offered the code.
    Type { code: String, expires: u64 },
    /// Pairing 2: the other device has not answered yet.
    Waiting { expires: u64 },
    /// Pairing 2: the other device answered. Both devices show these six digits.
    Compare { digits: String, expires: u64 },
}

/// What a person is told before a device is removed.
#[derive(Debug, Clone, Default)]
pub struct RemovalPreview {
    /// Devices that cannot take the new account key and must pair again afterwards.
    pub must_pair_again: Vec<String>,
}

/// What the Devices page shows about the recovery key.
#[derive(Debug, Clone, Default)]
pub struct RecoverySummary {
    /// The server can keep a recovery key of its own, so one can be made.
    pub available: bool,
    /// The account has recovery data of its own. Without it the recovery key is the account's first key.
    pub has_own: bool,
    /// When the server last stored recovery data, in seconds.
    pub set_at: Option<i64>,
    /// A recovery key was made and the person has not confirmed saving it.
    pub unsaved: bool,
}

/// How removing a device ended.
pub struct RemovalNotice {
    /// A recovery key made on the way. It is shown once, whether or not the removal finished.
    pub recovery_key: Option<String>,
    /// The names of the devices that must pair again, or what went wrong.
    pub result: Result<Vec<String>, String>,
}

/// What the person did on the device that offered the code.
pub enum PairingApproval {
    /// Pairing 1: the code the new device shows, typed here.
    Typed(String),
    /// Pairing 2: the device the person picked, after the digits matched.
    Hello(Box<PairingHello>),
}

enum SyncUiMessage {
    PassCompleted {
        generation: u64,
        updated: usize,
        deleted: usize,
        library_changed: bool,
        inbox: usize,
        unopenable_inbox: usize,
    },
    Devices {
        generation: u64,
        /// The recovery generation when the list was asked for.
        recovery_generation: u64,
        list: ServerDeviceList,
        info: ServerInfo,
    },
    KeysChanged {
        generation: u64,
        chain: Vec<u8>,
    },
    ShareCreated {
        generation: u64,
        link: String,
    },
    Error {
        generation: u64,
        message: String,
    },
    AccountHeld {
        generation: u64,
        kind: String,
    },
    SignInNeeded {
        generation: u64,
    },
    SetupFinished {
        generation: u64,
    },
}

enum EnrollNote {
    Draft {
        server: String,
        account: String,
        ack: tokio::sync::oneshot::Sender<()>,
    },
    Accepted {
        account: String,
        ack: tokio::sync::oneshot::Sender<()>,
    },
    Done(Result<EnrollSuccess, EnrollFailure>),
}

struct EnrollSuccess {
    session: SyncSession,
    recovery: String,
    persistence: SyncPersistence,
    start_worker: bool,
    hold: Option<String>,
    notice: Option<SyncNotice>,
}

struct EnrollFailure {
    message: String,
    clear_draft: bool,
    server: String,
    account: String,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum PassAction {
    Return,
    Pause,
    Continue,
}

enum PassOutcome {
    Retired { kind: String },
    Oidc(String),
    Pause,
}

struct SyncWorkerHandle {
    handle: tokio::task::JoinHandle<()>,
    wake: Arc<tokio::sync::Notify>,
    /// Set to make the worker look for a newer account key at its next pass, instead of at its next check.
    recheck_keys: Arc<AtomicBool>,
}

/// A device as the server lists it, with when it was last seen and what can be done to it.
#[derive(Debug, Clone)]
pub struct ListedDevice {
    pub id: String,
    pub name: String,
    pub platform: String,
    pub is_this_device: bool,
    pub last_seen_at: i64,
    pub can_remove: bool,
}

/// A sync state the person has to act on. The Devices page shows it at the top until it is settled.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum SyncNotice {
    /// The server wants a separate sign-in, which Yank on Linux cannot do.
    SignInRequired,
    /// The saved account key is missing or does not match, so the computer has to pair again.
    ReconnectRequired,
    /// Account creation stopped before it finished, so the computer has to connect again.
    SetupUnfinished,
    /// The keyring did not answer, so the saved account key could not be read.
    KeyringUnavailable,
}

#[derive(Clone)]
pub struct AppContext {
    pub app: adw::Application,
    pub settings: Rc<RefCell<Settings>>,
    pub storage: Rc<RefCell<Storage>>,
    pub clipboard: ClipboardMonitor,
    pub portal_status: Rc<RefCell<PortalShortcutsStatus>>,
    pub runtime: Arc<tokio::runtime::Runtime>,
    pub sync_session: Rc<RefCell<Option<SyncSession>>>,
    pub sync_persistence: Rc<RefCell<Option<SyncPersistence>>>,
    sync_notice: Rc<Cell<Option<SyncNotice>>>,
    speech: Rc<RefCell<voice::SpeechState>>,
    reading: Rc<RefCell<Option<read_aloud::Reading>>>,
    server_devices: Rc<RefCell<Option<(ServerDeviceList, ServerInfo)>>>,
    unsaved_recovery: Rc<RefCell<Option<String>>>,
    /// The requests that set up or replace recovery data. While one is in flight, or a device list was fetched
    /// around one, the keyring copy of the recovery key made for it is not cleaned up.
    recovery_requests: Arc<RecoveryActivity>,
    sync_generation: Arc<AtomicU64>,
    sync_worker: Rc<RefCell<Option<SyncWorkerHandle>>>,
    pairing_join_task: Rc<RefCell<Option<tokio::task::JoinHandle<()>>>>,
    prune_timer: Rc<RefCell<Option<glib::SourceId>>>,
    clip_delete_timer: Rc<RefCell<Option<glib::SourceId>>>,
    sync_ui_tx: tokio::sync::mpsc::UnboundedSender<SyncUiMessage>,
    portal_tx: tokio::sync::mpsc::UnboundedSender<PortalEvent>,
    panel: Rc<RefCell<Option<PanelWindow>>>,
    first_run: Rc<RefCell<Option<FirstRunWindow>>>,
    preferences_dialog: Rc<RefCell<Option<adw::Dialog>>>,
    bg_hold: Rc<RefCell<Option<gio::ApplicationHoldGuard>>>,
    enrollment_reserved: Rc<Cell<bool>>,
    /// The window that was in front when the panel opened, the one a layout command moves.
    front_window: Rc<RefCell<Option<String>>>,
    /// Watches for agents while Keep awake for agents is on.
    keep_awake: Rc<RefCell<Option<tokio::task::JoinHandle<()>>>>,
    /// Keeps the computer awake until it is turned off or a program ends.
    awake_hold: Rc<RefCell<Option<awake::AwakeHold>>>,
    /// The frame each window had before Yank last moved it, for "Restore window".
    window_frames: Rc<RefCell<HashMap<String, Rect>>>,
    lan: Rc<RefCell<Option<crate::lan::Service>>>,
}

/// Names in a sentence: "Claude Code", "Claude Code and Codex", "Claude Code, Codex and Grok".
fn join_names(names: &[String]) -> String {
    match names {
        [] => String::new(),
        [only] => only.clone(),
        [rest @ .., last] => format!("{} and {last}", rest.join(", ")),
    }
}

impl AppContext {
    pub fn update_settings<F: FnOnce(&mut Settings)>(&self, f: F) {
        {
            let mut s = self.settings.borrow_mut();
            f(&mut s);
            crate::provider::set_enabled(s.speech_provider_on);
            if let Err(err) = save_settings(&s) {
                eprintln!("yank: could not save settings: {err}");
            }
        }
        if let Some(panel) = self.panel.borrow().as_ref() {
            panel.refresh_if_visible();
        }
    }

    pub fn save_cloudflare_client_id(&self, text: &str) -> Result<(), String> {
        let client_id = private::normalize_cloudflare_client_id(text).map_err(|err| err.to_string())?;
        let mut settings = self.settings.borrow_mut();
        if settings.cloudflare_client_id != client_id {
            let previous = std::mem::replace(&mut settings.cloudflare_client_id, client_id);
            if let Err(err) = save_settings(&settings) {
                settings.cloudflare_client_id = previous;
                eprintln!("yank: could not save the Cloudflare client ID: {err}");
                return Err("Could not save the Cloudflare client ID. Try again.".to_string());
            }
        }
        Ok(())
    }

    pub fn capture_clipboard_now(&self) {
        self.clipboard.capture_now(&self.storage, &self.settings);
    }

    pub fn show_panel(&self) {
        if let Some(w) = self.panel.borrow().as_ref() {
            w.show();
        }
    }

    /// Opens the panel on an empty note.
    fn open_new_note(&self) {
        if let Some(panel) = self.panel.borrow().as_ref() {
            panel.open_new_note();
        }
    }

    pub fn toggle_panel(&self) {
        if let Some(w) = self.panel.borrow().as_ref() {
            w.toggle();
        }
    }

    pub fn show_first_run(&self) {
        if let Some(w) = self.first_run.borrow().as_ref() {
            w.show();
        }
    }

    pub fn complete_first_run(&self) {
        self.update_settings(|s| s.first_run_completed = true);
    }

    pub fn request_portal_shortcuts(&self) {
        let s = self.settings.borrow();
        let panel_pref = s.panel_shortcut.clone();
        let commands = available_command_shortcuts(&s);
        let tx = self.portal_tx.clone();
        self.runtime.spawn(async move {
            bind_global_shortcuts(panel_pref, commands, tx).await;
        });
    }

    pub fn open_preferences(&self, initial_page: Option<PreferencesPageId>) {
        if let Some(existing) = self.preferences_dialog.borrow().clone() {
            if let Some(page_id) = initial_page {
                existing.set_visible_page_name(page_id.name());
            }
            existing.present(None::<&gtk4::Widget>);
            return;
        }
        let dialog = present_preferences(None, self, initial_page);
        let slot = self.preferences_dialog.clone();
        dialog.connect_closed(move |_| {
            let _ = slot.borrow_mut().take();
        });
        *self.preferences_dialog.borrow_mut() = Some(dialog);
    }

    pub fn confirm_clear_clipboard_history(
        &self,
        parent: Option<&gtk4::Widget>,
        on_result: Option<Rc<dyn Fn(Result<bool, String>)>>,
    ) {
        let synced = self.has_active_sync();
        let body = if synced {
            "This permanently deletes all saved clips on this computer and your synced devices."
        } else {
            "This permanently deletes all saved clips on this computer."
        };
        let alert = adw::AlertDialog::new(Some("Clear clipboard history?"), Some(body));
        alert.add_response("cancel", "Cancel");
        alert.add_response("confirm", "Clear history");
        alert.set_response_appearance("confirm", adw::ResponseAppearance::Destructive);
        alert.set_default_response(Some("cancel"));
        alert.set_close_response("cancel");
        let this = self.clone();
        alert.connect_response(None, move |_dlg, response| {
            if response == "confirm" {
                let outcome = this.clear_clipboard_history_now(on_result.is_none());
                if let Some(ref cb) = on_result {
                    cb(outcome);
                }
            }
        });
        alert.present(parent);
    }

    fn clear_clipboard_history_now(&self, show_window_toast: bool) -> Result<bool, String> {
        let synced = self.has_active_sync();
        if let Err(err) = self.storage.borrow().clear_all_clips() {
            eprintln!("yank: could not clear clipboard history: {err}");
            let msg = format!("Could not clear history: {err}");
            if show_window_toast {
                self.toast_active_window(&msg);
            }
            return Err(msg);
        }
        self.refresh_clip_history();
        self.wake_sync();
        self.finalize_clip_deletions();
        if show_window_toast {
            self.toast_active_window(if synced {
                "Clipboard history cleared on all devices"
            } else {
                "Clipboard history cleared"
            });
        }
        Ok(synced)
    }

    fn active_parent_widget(&self) -> Option<gtk4::Widget> {
        if let Some(panel) = self.panel.borrow().as_ref()
            && panel.widget().is_visible()
        {
            return Some(panel.widget().clone().upcast());
        }
        None
    }

    pub fn run_command(&self, cmd: CommandId) {
        match cmd {
            CommandId::OpenPreferences => self.open_preferences(None),
            CommandId::OpenDevices => self.open_preferences(Some(PreferencesPageId::Devices)),
            CommandId::OpenFirstRun => self.show_first_run(),
            CommandId::TogglePauseCapture => {
                let paused = !self.settings.borrow().capture_paused;
                self.update_settings(|s| s.capture_paused = paused);
                self.toast_active_window(if paused {
                    "Capture paused"
                } else {
                    "Capture resumed"
                });
            }
            CommandId::IgnoreNextCopy => {
                self.clipboard.set_ignore_next();
                self.toast_active_window("Next copy will be ignored");
            }
            CommandId::NewSavedItem => self.open_save_dialog(None),
            CommandId::NewNote => self.open_new_note(),
            CommandId::Save => self.save_selection(),
            CommandId::Dictate => self.toggle_dictation(),
            CommandId::PasteLastDictation => self.paste_last_dictation(),
            CommandId::PastePlainText => self.paste_newest_as_plain_text(),
            CommandId::EmptyClipboardLater => self.empty_clipboard_later(),
            CommandId::ReadAloud => self.toggle_read_selection(),
            CommandId::RecordMeeting => self.toggle_meeting(),
            CommandId::Digest => self.open_digest(),
            CommandId::CleanLink => self.clean_link_on_clipboard(),
            CommandId::PasteSeveral => {
                self.show_panel();
                self.toast_active_window(PASTE_SEVERAL_HINT);
            }
            CommandId::Layout(placement) => self.place_front_window(placement),
            CommandId::RestoreWindow => self.restore_front_window(),
            CommandId::KeepAwakeForAgents => self.toggle_keep_awake(),
            CommandId::KeepAwakeUntilCommandEnds => self.keep_awake_until_program_ends(),
            CommandId::AwakeOneHour => self.keep_awake_for_one_hour(),
            CommandId::AwakeIndefinitely => self.toggle_awake_indefinitely(),
            CommandId::Ask => self.open_ask(),
            CommandId::HandOffToAgent => self.hand_off_to_agent(),
            CommandId::CaptureArea => self.capture_area(),
            CommandId::GrabText => self.grab_text(),
            CommandId::ReadQr => self.read_qr(),
            CommandId::PickColour => self.pick_colour(),
            CommandId::ClearClipboardHistory => {
                let parent = self.active_parent_widget();
                self.confirm_clear_clipboard_history(parent.as_ref(), None);
            }
            CommandId::Quit => self.quit_application(),
        }
    }

    /// Ends the program, after keeping a meeting that is still being recorded.
    pub fn quit_application(&self) {
        self.keep_meeting_at_quit();
        drop(self.stop_sync_worker());
        drop(self.sync_session.borrow_mut().take());
        let _ = self.bg_hold.borrow_mut().take();
        self.app.quit();
    }

    /// Keeps `clip` as the newest clip and tells the person.
    fn keep_capture(&self, clip: ClipItem, message: &str) {
        if self.clipboard.keep_own_clip(&clip, &self.storage) {
            self.tell(message);
        } else {
            self.tell(CAPTURE_NOT_KEPT);
        }
    }

    /// Whether Keep awake for agents is watching.
    pub fn is_keeping_agents_awake(&self) -> bool {
        self.keep_awake.borrow().as_ref().is_some_and(|task| !task.is_finished())
    }

    /// Starts watching for agents, or stops when it is already on.
    fn toggle_keep_awake(&self) {
        if let Some(task) = self.keep_awake.borrow_mut().take() {
            let watching = !task.is_finished();
            task.abort();
            if watching {
                self.tell("Keep awake for agents is off");
                return;
            }
        }
        let options = {
            let settings = self.settings.borrow();
            keep_awake::Options {
                extra_programs: settings.keep_awake_programs.clone(),
                lid_closed: settings.keep_awake_lid_closed,
            }
        };
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        *self.keep_awake.borrow_mut() = Some(self.runtime.spawn(keep_awake::watch(options, tx)));
        let ctx = self.clone();
        glib::spawn_future_local(async move {
            while let Some(event) = rx.recv().await {
                ctx.on_keep_awake_event(event);
            }
        });
        self.tell("Keeping this computer awake while an agent runs");
    }

    fn on_keep_awake_event(&self, event: keep_awake::Event) {
        match event {
            keep_awake::Event::Finished { session, ended_at_ms } | keep_awake::Event::ProgramEnded { session, ended_at_ms } => {
                let minutes = ((ended_at_ms - session.started_at_ms) as f64 / MILLISECONDS_PER_MINUTE).round().max(1.0);
                self.keep_awake_alert(
                    format!("{} finished", join_names(&session.agents)),
                    format!("Ran for {minutes} min. This computer can sleep again."),
                    "finished",
                    &session,
                    ended_at_ms,
                );
            }
            keep_awake::Event::Stalled { session } => {
                let minutes = keep_awake::STALL_WINDOW.as_secs() / SECONDS_PER_MINUTE;
                self.keep_awake_alert(
                    format!("{} stopped answering", join_names(&session.agents)),
                    format!("No activity for {minutes} minutes. This computer is still awake."),
                    "stalled",
                    &session,
                    now_millis(),
                );
            }
            keep_awake::Event::NoAgent => self.tell("No agent started, so nothing is kept awake"),
            keep_awake::Event::CannotHold => self.tell("Could not keep this computer awake"),
            keep_awake::Event::LidHeld(true) => self.tell("Working with the lid closed"),
            keep_awake::Event::LidHeld(false) => self.tell("On battery, so the lid works as usual"),
            keep_awake::Event::LidHot => self.tell("Too warm, so the lid works as usual"),
            keep_awake::Event::LidFailed => self.tell("Could not keep working with the lid closed"),
            keep_awake::Event::TimeUp => self.tell("The hour is up. This computer can sleep again"),
        }
    }

    /// Shows the alert on this computer and, when the person wants it, writes it to the `notices` collection and
    /// sends it to their phones.
    fn keep_awake_alert(&self, title: String, body: String, state: &str, session: &keep_awake::Session, ended_at_ms: i64) {
        let note = gio::Notification::new(&title);
        note.set_body(Some(&body));
        self.app.send_notification(Some(KEEP_AWAKE_NOTIFICATION_ID), &note);
        if self.settings.borrow().keep_awake_tell_phone {
            self.send_keep_awake_notice(&title, &body, state, session, ended_at_ms);
        }
    }

    fn send_keep_awake_notice(&self, title: &str, body: &str, state: &str, session: &keep_awake::Session, ended_at_ms: i64) {
        let Some(sync) = self.sync_session.borrow().clone() else {
            return;
        };
        let device_id = self.settings.borrow().device_id_hex.clone();
        let record_id = hex::encode(random_bytes::<ID_SIZE>());
        let detail = serde_json::json!({
            "agent": join_names(&session.agents),
            "state": state,
            "startedAt": session.started_at_ms,
            "endedAt": ended_at_ms,
        });
        let notice = Notice::alert(record_id.clone(), TYPE_KEEP_AWAKE, &device_id, now_millis())
            .with_message(title, body)
            .with_detail(detail);
        if let Err(err) = self.storage.borrow().put_notice(&NoticeEntry::Live(notice)) {
            eprintln!("yank: could not write an agent alert for the other devices: {err}");
            return;
        }
        self.wake_sync();
        let (title, body) = (title.to_string(), body.to_string());
        let expires = now_unix_seconds() + PHONE_ALERT_LIFETIME_SECONDS;
        self.runtime.spawn(async move {
            if let Err(err) = sync
                .push_notice_to_phones(TYPE_KEEP_AWAKE, &title, &body, Some(&record_id), expires)
                .await
            {
                eprintln!("yank: could not alert the phones: {err}");
            }
        });
    }

    /// Notes the window in front, before the panel takes the focus.
    pub fn note_front_window(&self) {
        let front = if window_layout::available() { window_layout::front_window() } else { None };
        *self.front_window.borrow_mut() = front;
    }

    fn place_front_window(&self, placement: Placement) {
        let Some(window) = self.front_window.borrow().clone() else {
            self.tell(window_layout::NO_WINDOW_TO_MOVE);
            return;
        };
        let ctx = self.clone();
        self.run_background(window_layout::work_area(), move |work_area| {
            // The displays can only be read on the interface thread, so the move starts from here.
            let screens = window_layout::screens(work_area);
            let moved = window.clone();
            let ctx_done = ctx.clone();
            ctx.run_background(
                async move { window_layout::place(&moved, placement, &screens).await },
                move |result| match result {
                    Ok(previous) => {
                        ctx_done.window_frames.borrow_mut().insert(window, previous);
                    }
                    Err(message) => ctx_done.tell(&message),
                },
            );
        });
    }

    fn restore_front_window(&self) {
        let Some(window) = self.front_window.borrow().clone() else {
            self.tell(window_layout::NO_WINDOW_TO_MOVE);
            return;
        };
        let Some(frame) = self.window_frames.borrow_mut().remove(&window) else {
            self.tell(window_layout::NOTHING_TO_RESTORE);
            return;
        };
        let ctx = self.clone();
        self.run_background(
            async move { window_layout::restore(&window, frame).await },
            move |result| {
                if let Err(message) = result {
                    ctx.tell(&message);
                }
            },
        );
    }

    fn capture_area(&self) {
        let ctx = self.clone();
        self.run_background(capture::capture_area(), move |result| match result {
            Ok(Captured::Done(bytes)) => {
                let device_name = ctx.settings.borrow().device_name.clone();
                let clip = ClipItem::new_image(bytes, Some(CAPTURE_SOURCE.to_string()), device_name);
                ctx.keep_capture(clip, "Capture copied");
            }
            Ok(Captured::Cancelled) => {}
            Err(message) => ctx.tell(&message),
        });
    }

    fn grab_text(&self) {
        let ctx = self.clone();
        self.run_background(capture::grab_text(), move |result| match result {
            Ok(Captured::Done(text)) => {
                let device_name = ctx.settings.borrow().device_name.clone();
                let clip = ClipItem::new_text(text, Some(GRAB_TEXT_SOURCE.to_string()), device_name);
                ctx.keep_capture(clip, "Text copied");
            }
            Ok(Captured::Cancelled) => {}
            Err(message) => ctx.tell(&message),
        });
    }

    fn read_qr(&self) {
        let ctx = self.clone();
        self.run_background(capture::read_qr(), move |result| match result {
            Ok(Captured::Done(text)) => {
                let device_name = ctx.settings.borrow().device_name.clone();
                let clip = ClipItem::new_text(text, Some(READ_QR_SOURCE.to_string()), device_name);
                ctx.keep_capture(clip, "QR code copied");
            }
            Ok(Captured::Cancelled) => {}
            Err(message) => ctx.tell(&message),
        });
    }

    fn pick_colour(&self) {
        let ctx = self.clone();
        self.run_background(capture::pick_colour(), move |result| match result {
            Ok(Captured::Done(hex)) => {
                let device_name = ctx.settings.borrow().device_name.clone();
                let clip = ClipItem::new_text(hex, Some(PICK_COLOUR_SOURCE.to_string()), device_name);
                ctx.keep_capture(clip, "Colour copied");
            }
            Ok(Captured::Cancelled) => {}
            Err(message) => ctx.tell(&message),
        });
    }

    fn clean_link_on_clipboard(&self) {
        let ctx = self.clone();
        self.clipboard.clean_link_on_clipboard(move |outcome| {
            ctx.tell(match outcome {
                CleanLinkOutcome::Cleaned => "Link cleaned",
                CleanLinkOutcome::NothingToClean => "No tracking found",
                CleanLinkOutcome::Failed => "Could not clean the link",
            });
        });
    }

    pub fn refresh_clip_history(&self) {
        if let Some(panel) = self.panel.borrow().as_ref() {
            panel.refresh_if_visible();
        }
    }

    fn finalize_clip_deletions(&self) {
        let result = self.storage.borrow().finalize_expired_clip_deletes(self.sync_configured());
        if let Some(panel) = self.panel.borrow().as_ref() {
            panel.refresh_undo_toast();
        }
        match result {
            Ok(count) => {
                if count != 0 {
                    self.wake_sync();
                }
                match self.storage.borrow().checkpoint_clip_deletions() {
                    Ok(true) => self.schedule_clip_deletions(),
                    Ok(false) => self.set_clip_delete_timer(Some(CLIP_DELETE_RETRY_DELAY)),
                    Err(err) => {
                        eprintln!("yank: could not checkpoint deleted clips: {err}");
                        self.set_clip_delete_timer(Some(CLIP_DELETE_RETRY_DELAY));
                    }
                }
            }
            Err(err) => {
                eprintln!("yank: could not finalize expired clip deletions: {err}");
                self.set_clip_delete_timer(Some(CLIP_DELETE_RETRY_DELAY));
            }
        }
    }

    pub fn schedule_clip_deletions(&self) {
        let delay = match self.storage.borrow().next_clip_delete_deadline() {
            Ok(deadline) => deadline.map(|at| {
                Duration::from_millis(at.saturating_sub(now_millis()).max(0) as u64)
            }),
            Err(err) => {
                eprintln!("yank: could not read clip deletion deadline: {err}");
                Some(CLIP_DELETE_RETRY_DELAY)
            }
        };
        self.set_clip_delete_timer(delay);
    }

    fn set_clip_delete_timer(&self, delay: Option<Duration>) {
        if let Some(timer) = self.clip_delete_timer.borrow_mut().take() {
            timer.remove();
        }
        if let Some(delay) = delay {
            let this = self.clone();
            let timer = glib::timeout_add_local_once(delay, move || {
                this.clip_delete_timer.borrow_mut().take();
                this.finalize_clip_deletions();
            });
            *self.clip_delete_timer.borrow_mut() = Some(timer);
        }
    }

    /// The person's "Keep clips for" choice: kept here and published to the other devices.
    pub fn choose_retention(&self, choice: RetentionDays) {
        self.update_settings(|s| s.retention = choice);
        if let Err(err) = self.storage.borrow().choose_keep_for(choice.days()) {
            eprintln!("yank: could not record the Keep clips for choice: {err}");
        }
        self.prune_expired_clips();
        self.wake_sync();
    }

    /// Takes the choice another device synced.
    fn adopt_synced_retention(&self) {
        let (days, _) = self.storage.borrow().keep_for_state();
        let Some(choice) = days.and_then(RetentionDays::from_days) else {
            return;
        };
        if self.settings.borrow().retention != choice {
            self.update_settings(|s| s.retention = choice);
            self.prune_expired_clips();
        }
    }

    pub fn prune_expired_clips(&self) {
        let mut pruned_total = 0usize;
        let max_age = self.settings.borrow().retention.max_age_millis();
        if let Some(max_age) = max_age {
            let cutoff = now_millis().saturating_sub(max_age);
            match self.storage.borrow().prune_older_than(cutoff, self.sync_configured()) {
                Ok(pruned) => pruned_total += pruned,
                Err(err) => {
                    eprintln!("yank: could not prune expired clips: {err}");
                }
            }
            match self.storage.borrow().delete_expired_file_clips(cutoff, now_millis()) {
                Ok(pruned) => pruned_total += pruned,
                Err(err) => eprintln!("yank: could not delete expired file clips: {err}"),
            }
        }
        if pruned_total > 0 {
            self.wake_sync();
            self.refresh_clip_history();
        }
        self.schedule_next_prune();
    }

    pub fn schedule_next_prune(&self) {
        let prev = self.prune_timer.borrow_mut().take();
        if let Some(source_id) = prev {
            source_id.remove();
        }
        let Some(max_age) = self.settings.borrow().retention.max_age_millis() else {
            return;
        };
        let storage = self.storage.borrow();
        let oldest = [storage.next_expirable_timestamp_ms().ok().flatten(), storage.oldest_file_clip_ms().ok().flatten()]
            .into_iter()
            .flatten()
            .min();
        drop(storage);
        let Some(oldest_ts) = oldest else {
            return;
        };
        let expires_at = oldest_ts.saturating_add(max_age);
        let delay_ms = (expires_at.saturating_sub(now_millis()).max(0) as u64)
            .clamp(PRUNE_MIN_DELAY_MS, PRUNE_MAX_DELAY_MS);
        let this = self.clone();
        let source_id = glib::timeout_add_local_once(Duration::from_millis(delay_ms), move || {
            let _ = this.prune_timer.borrow_mut().take();
            this.prune_expired_clips();
        });
        *self.prune_timer.borrow_mut() = Some(source_id);
    }

    pub fn request_background_permission(&self, autostart: bool) {
        self.runtime.spawn(async move {
            let _ = request_background_portal(autostart).await;
        });
    }

    pub fn has_active_sync(&self) -> bool {
        self.sync_session.borrow().is_some()
    }

    /// The sync state the person has to act on, if there is one.
    pub fn sync_notice(&self) -> Option<SyncNotice> {
        self.sync_notice.get()
    }

    /// The server no longer knows this account. Clips stay; the person adds the computer again or turns sync off.
    pub fn account_removed(&self) -> bool {
        self.settings.borrow().sync_stopped == ACCOUNT_GONE
    }

    fn sync_configured(&self) -> bool {
        let settings = self.settings.borrow();
        settings.sync_mode == SyncMode::SelfHosted && !settings.sync_account_id_hex.is_empty()
    }

    /// The devices and recovery key of the account last synced with, which no other account may show.
    fn forget_account_listings(&self) {
        *self.server_devices.borrow_mut() = None;
        *self.unsaved_recovery.borrow_mut() = None;
    }

    pub fn active_sync_scope(&self) -> Option<String> {
        self.sync_session
            .borrow()
            .as_ref()
            .map(SyncSession::account_scope)
    }

    /// What the recovery row shows, as far as the last device list tells.
    pub fn recovery_summary(&self) -> RecoverySummary {
        let held = self.server_devices.borrow();
        let unsaved = self.unsaved_recovery.borrow().is_some();
        let Some((list, info)) = held.as_ref() else {
            return RecoverySummary { unsaved, ..RecoverySummary::default() };
        };
        RecoverySummary {
            available: info.rotates_keys(),
            has_own: list.recovery_data.is_some(),
            set_at: list.recovery_set_at,
            unsaved,
        }
    }

    /// The recovery key that was made and not yet confirmed saved.
    pub fn unsaved_recovery_key(&self) -> Option<String> {
        self.unsaved_recovery.borrow().clone()
    }

    pub fn note_unsaved_recovery_key(&self, key: &str) {
        *self.unsaved_recovery.borrow_mut() = Some(key.to_string());
    }

    /// The person confirmed saving the recovery key: the copy in the keyring is not needed any more.
    pub fn recovery_key_saved(&self) {
        *self.unsaved_recovery.borrow_mut() = None;
        let Some(server) = self.sync_session.borrow().as_ref().map(|session| session.server_address().to_string()) else {
            return;
        };
        self.runtime.spawn(async move {
            if let Err(err) = secret_store::delete_unsaved_recovery(&server).await {
                eprintln!("yank: could not clear the saved recovery key: {err}");
            }
        });
    }

    /// Drops the unsaved recovery key when the server holds the recovery data of another key, which another
    /// device set up first: the key here is useless, so it is never shown for saving.
    /// A list that was fetched while a recovery request started or ended, or is still running, is not trusted.
    fn drop_unsaved_recovery_of_other_key(&self, list: &ServerDeviceList, fetched_at: u64) {
        let Some(listed) = list.recovery_data.as_ref() else {
            return;
        };
        if self.recovery_requests.in_flight() || self.recovery_requests.generation() != fetched_at {
            return;
        }
        let unsaved = self.unsaved_recovery.borrow().clone();
        if let Some(text) = unsaved
            && recovery_handle_matches(&text, &listed.handle) == Ok(false)
        {
            self.recovery_key_saved();
        }
    }

    /// Brings back a recovery key that was made and never confirmed, such as after a crash.
    fn load_unsaved_recovery(&self) {
        let Some(server) = self.sync_session.borrow().as_ref().map(|session| session.server_address().to_string()) else {
            return;
        };
        let slot = self.unsaved_recovery.clone();
        self.run_background(
            async move { secret_store::load_unsaved_recovery(&server).await },
            move |loaded| match loaded {
                Ok(Some(recovery)) => *slot.borrow_mut() = Some(encode_recovery_key(&recovery)),
                Ok(None) => {}
                Err(err) => eprintln!("yank: could not read the unsaved recovery key: {err}"),
            },
        );
    }

    /// Makes a recovery key for the account: its first one, or a new one that ends the old one. A new one may
    /// collect a newer account key first, so the sync worker stops until it is settled and restarts on the key that
    /// is then current.
    pub fn make_recovery_key<F: FnOnce(Result<String, String>) + 'static>(&self, replace: bool, on_done: F) {
        let Some(mut session) = self.sync_session.borrow().clone() else {
            on_done(Err(NOT_CONNECTED_MESSAGE.to_string()));
            return;
        };
        let persistence = self
            .sync_persistence
            .borrow()
            .clone()
            .unwrap_or(SyncPersistence::Durable);
        let this = self.clone();
        if replace {
            drop(self.stop_sync_worker());
        }
        let request = RecoveryRequest::open(&self.recovery_requests);
        self.run_background(
            async move {
                let _request = request;
                let made = if replace {
                    session.replace_recovery().await
                } else {
                    session.establish_recovery().await
                };
                (session, made.map(|recovery| encode_recovery_key(&recovery)).map_err(|err| err.to_string()))
            },
            move |(session, made)| {
                if replace {
                    this.install_sync_session(session, persistence);
                }
                on_done(made);
            },
        );
    }

    /// The devices the server lists, or `None` before it has been asked or while it cannot be reached.
    pub fn listed_devices(&self) -> Option<Vec<ListedDevice>> {
        let held = self.server_devices.borrow();
        let (list, info) = held.as_ref()?;
        let rotates_keys = info.rotates_keys();
        let platforms: HashMap<String, String> = self
            .active_sync_scope()
            .and_then(|scope| self.storage.borrow().list_devices(&scope).ok())
            .unwrap_or_default()
            .into_iter()
            .map(|device| (device.name, device.platform))
            .collect();
        let mut devices: Vec<ListedDevice> = list
            .devices
            .iter()
            .map(|device| ListedDevice {
                id: device.id.clone(),
                name: if device.name.is_empty() { "Device".to_string() } else { device.name.clone() },
                platform: if device.kind == "browser" {
                    "web".to_string()
                } else {
                    platforms.get(&device.name).cloned().unwrap_or_default()
                },
                is_this_device: device.current,
                last_seen_at: device.seen_at(),
                can_remove: !device.current && rotates_keys,
            })
            .collect();
        devices.sort_by(|a, b| {
            b.is_this_device
                .cmp(&a.is_this_device)
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });
        Some(devices)
    }

    fn stop_sync_worker(&self) -> Option<tokio::task::JoinHandle<()>> {
        self.sync_generation.fetch_add(1, Ordering::SeqCst);
        let worker = self.sync_worker.borrow_mut().take().map(|worker| {
            worker.handle.abort();
            worker.handle
        });
        if let Some(join_task) = self.pairing_join_task.borrow_mut().take() {
            join_task.abort();
        }
        worker
    }

    /// Stops syncing and leaves the account. The server is told in the background; `on_done` runs when it has
    /// answered and this computer has forgotten the account.
    pub fn disconnect_sync<F: FnOnce() + 'static>(&self, on_done: F) {
        self.enrollment_reserved.set(false);
        let old_server = self
            .sync_session
            .borrow()
            .as_ref()
            .map(|s| s.server_address().to_string())
            .or_else(|| {
                let s = self.settings.borrow().sync_server_address.clone();
                (!s.is_empty()).then_some(s)
            });
        let old_account = self
            .sync_session
            .borrow()
            .as_ref()
            .map(SyncSession::account_id_hex)
            .or_else(|| {
                let a = self.settings.borrow().sync_account_id_hex.clone();
                (!a.is_empty()).then_some(a)
            });
        let revoke_session = self.sync_session.borrow().clone();
        let server_ended = matches!(
            self.settings.borrow().sync_stopped.as_str(),
            ACCOUNT_GONE
        );
        self.update_settings(|s| s.sync_stopped = TURNING_OFF.to_string());
        self.refresh_lan_service();

        let worker = self.stop_sync_worker();
        let revoke_server = old_server.clone().unwrap_or_default();
        let revoke_account = old_account.clone().unwrap_or_default();
        let provider = self.settings.borrow().sync_provider(&revoke_server);
        let this = self.clone();
        self.run_background(
            async move {
                if let Some(worker) = worker
                    && let Err(err) = worker.await
                    && !err.is_cancelled()
                {
                    eprintln!("yank: sync worker stopped unexpectedly during disconnect");
                }
                if server_ended {
                    return;
                }
                if let Some(session) = revoke_session {
                    session.revoke_own_grant().await;
                } else {
                    crate::sync::revoke_on_disconnect(&revoke_server, &revoke_account, provider).await;
                }
            },
            move |()| {
                this.forget_sync_account(old_server, old_account);
                on_done();
            },
        );
    }

    fn forget_sync_account(&self, old_server: Option<String>, old_account: Option<String>) {
        *self.sync_session.borrow_mut() = None;
        *self.sync_persistence.borrow_mut() = None;
        self.refresh_lan_service();
        self.forget_account_listings();
        self.sync_notice.set(None);
        let removed_account = old_account.clone().unwrap_or_default();
        let epoch = secret_store::begin_account_removal(&removed_account);
        let headers_epoch = secret_store::begin_headers_removal();
        self.update_settings(|s| {
            s.sync_mode = SyncMode::Off;
            s.sync_account_id_hex.clear();
            s.pending_account_creation = false;
            s.pending_setup = false;
            s.sync_stopped.clear();
        });
        self.finalize_clip_deletions();
        self.runtime.spawn(async move {
            let _ = secret_store::delete_seed(old_server.as_deref(), old_account.as_deref(), epoch)
                .await;
            let _ = secret_store::delete_custom_headers(headers_epoch).await;
        });
    }

    pub fn save_custom_headers<F: FnOnce(Result<Option<SyncPersistence>, String>) + 'static>(
        &self,
        server_address: String,
        headers: Vec<secret_store::CustomHeader>,
        on_done: F,
    ) {
        let epoch = match secret_store::set_session_headers(&server_address, &headers) {
            Ok(epoch) => epoch,
            Err(err) => {
                on_done(Err(err.to_string()));
                return;
            }
        };
        self.wake_sync();
        let (tx, mut rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let stored = secret_store::StoredHeaders {
                server: server_address,
                headers,
            };
            let outcome = match secret_store::persist_custom_headers(stored, epoch).await {
                Ok(()) => Ok(Some(SyncPersistence::Durable)),
                Err(secret_store::SecretStoreError::Superseded) => Ok(None),
                Err(secret_store::SecretStoreError::InvalidHeader(msg)) => Err(msg.to_string()),
                Err(err) => Ok(Some(SyncPersistence::SessionOnly(err.to_string()))),
            };
            let _ = tx.send(outcome);
        });
        let mut cb_opt = Some(on_done);
        glib::timeout_add_local(Duration::from_millis(50), move || match rx.try_recv() {
            Ok(outcome) => {
                if let Some(cb) = cb_opt.take() {
                    cb(outcome);
                }
                glib::ControlFlow::Break
            }
            Err(tokio::sync::oneshot::error::TryRecvError::Empty) => glib::ControlFlow::Continue,
            Err(_) => {
                if let Some(cb) = cb_opt.take() {
                    cb(Err(CONNECTING_STOPPED.to_string()));
                }
                glib::ControlFlow::Break
            }
        });
    }

    pub fn enroll_with_cloudflare<F: FnOnce(Result<(String, SyncPersistence), String>) + 'static>(
        &self,
        on_done: F,
    ) {
        if self.enrollment_reserved.replace(true) {
            on_done(Err("Account creation is already in progress.".to_string()));
            return;
        }
        let client_id = self.settings.borrow().cloudflare_client_id.clone();
        let (tx, mut rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let _ = tx.send(private::discover_cloudflare(client_id.as_deref()).await);
        });
        let this = self.clone();
        let mut callback = Some(on_done);
        glib::timeout_add_local(Duration::from_millis(50), move || {
            let result = match rx.try_recv() {
                Ok(result) => result.map_err(|err| err.to_string()),
                Err(tokio::sync::oneshot::error::TryRecvError::Empty) => {
                    return glib::ControlFlow::Continue;
                }
                Err(_) => Err(CONNECTING_STOPPED.to_string()),
            };
            this.enrollment_reserved.set(false);
            if let Some(done) = callback.take() {
                match result {
                    Ok(invite) => this.enroll_with_invite(invite, SyncProvider::Cloudflare, true, done),
                    Err(err) => done(Err(err)),
                }
            }
            glib::ControlFlow::Break
        });
    }

    /// Connects with an invite link: keeps the headers and the web client address it names, then creates the
    /// account with the link's token.
    pub fn enroll_with_invite<F: FnOnce(Result<(String, SyncPersistence), String>) + 'static>(
        &self,
        invite: InviteLink,
        provider: SyncProvider,
        cloudflare_validated: bool,
        on_done: F,
    ) {
        if invite.provider.is_some_and(|required| {
            provider != required && !(required == SyncProvider::Cloudflare && provider == SyncProvider::Direct)
        }) {
            on_done(Err("Choose the connection named in this invite.".to_string()));
            return;
        }
        if let Err(err) = provider.validate_address(&invite.server_address) {
            on_done(Err(err.to_string()));
            return;
        }
        if let Some(address) = invite.web_client_address.as_deref()
            && let Err(err) = self.set_web_client_address(address)
        {
            on_done(Err(err));
            return;
        }
        let InviteLink {
            server_address,
            token,
            headers,
            ..
        } = invite;
        if headers.is_empty() {
            self.enroll_account(server_address, token, provider, cloudflare_validated, on_done);
            return;
        }
        let this = self.clone();
        let server = server_address.clone();
        self.save_custom_headers(server_address, headers, move |saved| match saved {
            Ok(_) => this.enroll_account(server, token, provider, cloudflare_validated, on_done),
            Err(err) => on_done(Err(err)),
        });
    }

    fn enroll_account<F: FnOnce(Result<(String, SyncPersistence), String>) + 'static>(
        &self,
        server_address: String,
        enrol_token: String,
        provider: SyncProvider,
        cloudflare_validated: bool,
        on_done: F,
    ) {
        let norm = match normalize_server_address(&server_address) {
            Ok(norm) => norm,
            Err(err) => {
                on_done(Err(err.to_string()));
                return;
            }
        };
        let settings = self.settings.borrow().clone();
        let reuse_account = if settings.pending_account_creation {
            let draft_server = normalize_server_address(&settings.sync_server_address).ok();
            if draft_server.as_deref() != Some(norm.as_str()) {
                on_done(Err(
                    "An account creation is already pending for another server. Disconnect first."
                        .to_string(),
                ));
                return;
            }
            if settings.sync_account_id_hex.is_empty() {
                on_done(Err(
                    "Account creation did not finish and the saved key is missing. Disconnect and start again."
                        .to_string(),
                ));
                return;
            }
            Some(settings.sync_account_id_hex.clone())
        } else {
            None
        };
        if self.enrollment_reserved.get() {
            on_done(Err("Account creation is already in progress.".to_string()));
            return;
        }
        self.enrollment_reserved.set(true);
        let device_id = settings.device_id();
        let device_name = settings.device_name.clone();
        let client_id = settings.cloudflare_client_id;
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        self.runtime.spawn(async move {
            let client = if cloudflare_validated {
                SyncClient::reconnect(&norm, provider)
            } else {
                SyncClient::new(&norm, provider, client_id)
            };
            run_enroll(
                tx,
                norm,
                client,
                enrol_token,
                device_id,
                device_name,
                reuse_account,
            )
            .await;
        });
        let this = self.clone();
        let mut cb_opt = Some(on_done);
        glib::timeout_add_local(Duration::from_millis(50), move || match rx.try_recv() {
            Ok(EnrollNote::Draft {
                server,
                account,
                ack,
            }) => {
                let blocked = {
                    let settings = this.settings.borrow();
                    !this.enrollment_reserved.get()
                        || (!settings.sync_account_id_hex.is_empty()
                            && settings.sync_account_id_hex != account)
                };
                if blocked {
                    drop(ack);
                    return glib::ControlFlow::Continue;
                }
                this.update_settings(|s| {
                    s.sync_providers.insert(server.clone(), provider);
                    s.sync_server_address = server;
                    s.sync_account_id_hex = account;
                    s.pending_account_creation = true;
                    s.pending_setup = true;
                    s.sync_stopped.clear();
                });
                let _ = ack.send(());
                glib::ControlFlow::Continue
            }
            Ok(EnrollNote::Accepted { account, ack }) => {
                let apply = {
                    let settings = this.settings.borrow();
                    this.enrollment_reserved.get()
                        && settings.pending_account_creation
                        && settings.sync_account_id_hex == account
                };
                if !apply {
                    drop(ack);
                    return glib::ControlFlow::Continue;
                }
                this.update_settings(|s| {
                    s.sync_mode = SyncMode::SelfHosted;
                    s.pending_account_creation = false;
                    s.pending_setup = true;
                    s.sync_stopped.clear();
                });
                let _ = ack.send(());
                glib::ControlFlow::Continue
            }
            Ok(EnrollNote::Done(Ok(success))) => {
                let reserved = this.enrollment_reserved.replace(false);
                if !reserved {
                    if let Some(cb) = cb_opt.take() {
                        cb(Err(
                            "Account creation stopped before it finished.".to_string(),
                        ));
                    }
                    return glib::ControlFlow::Break;
                }
                this.install_sync_session_with(
                    success.session,
                    success.persistence.clone(),
                    success.start_worker,
                );
                if let Some(kind) = success.hold {
                    this.update_settings(|s| {
                        s.sync_stopped = kind;
                    });
                    this.refresh_lan_service();
                }
                this.sync_notice.set(success.notice);
                if let Some(cb) = cb_opt.take() {
                    cb(Ok((success.recovery, success.persistence)));
                }
                glib::ControlFlow::Break
            }
            Ok(EnrollNote::Done(Err(failure))) => {
                this.enrollment_reserved.set(false);
                if failure.clear_draft {
                    let still_ours = {
                        let settings = this.settings.borrow();
                        settings.pending_account_creation
                            && settings.sync_account_id_hex == failure.account
                    };
                    if still_ours {
                        let epoch = secret_store::begin_account_removal(&failure.account);
                        let server = failure.server.clone();
                        let account = failure.account.clone();
                        this.runtime.spawn(async move {
                            let _ = secret_store::delete_seed(Some(&server), Some(&account), epoch)
                                .await;
                        });
                        this.update_settings(|s| {
                            if s.sync_account_id_hex == failure.account {
                                s.pending_account_creation = false;
                                s.pending_setup = false;
                                s.sync_mode = SyncMode::Off;
                                s.sync_account_id_hex.clear();
                                s.sync_stopped.clear();
                            }
                        });
                    }
                }
                if let Some(cb) = cb_opt.take() {
                    cb(Err(failure.message));
                }
                glib::ControlFlow::Break
            }
            Err(tokio::sync::mpsc::error::TryRecvError::Empty) => glib::ControlFlow::Continue,
            Err(tokio::sync::mpsc::error::TryRecvError::Disconnected) => {
                this.enrollment_reserved.set(false);
                if let Some(cb) = cb_opt.take() {
                    cb(Err(
                        "Account creation stopped before it finished.".to_string(),
                    ));
                }
                glib::ControlFlow::Break
            }
        });
    }

    pub fn join_with_recovery<F: FnOnce(Result<SyncPersistence, String>) + 'static>(
        &self,
        server_address: String,
        recovery_key: String,
        provider: SyncProvider,
        on_done: F,
    ) {
        let device_id = self.settings.borrow().device_id();
        let device_name = self.settings.borrow().device_name.clone();
        let client_id = self.settings.borrow().cloudflare_client_id.clone();
        let (tx, mut rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let res = match SyncClient::new(&server_address, provider, client_id) {
                Ok(client) => {
                    SyncSession::join_with_recovery_key(client, &recovery_key, device_id, device_name).await
                }
                Err(err) => Err(SyncError::Api(err)),
            };
            match res {
                Ok(session) => match persistence_of_stored_seed(
                    secret_store::store_seed(
                        session.server_address(),
                        &session.account_id_hex(),
                        &session.keys.chain,
                    )
                    .await,
                ) {
                    Ok(persistence) => {
                        let _ = tx.send(Ok((session, persistence)));
                    }
                    Err(err) => {
                        let _ = tx.send(Err(err));
                    }
                },
                Err(err) => {
                    let _ = tx.send(Err(err.to_string()));
                }
            }
        });
        let this = self.clone();
        let mut cb_opt = Some(on_done);
        glib::timeout_add_local(Duration::from_millis(50), move || match rx.try_recv() {
            Ok(Ok((session, persistence))) => {
                this.install_sync_session(session, persistence.clone());
                if let Some(cb) = cb_opt.take() {
                    cb(Ok(persistence));
                }
                glib::ControlFlow::Break
            }
            Ok(Err(err)) => {
                if let Some(cb) = cb_opt.take() {
                    cb(Err(err));
                }
                glib::ControlFlow::Break
            }
            Err(tokio::sync::oneshot::error::TryRecvError::Empty) => glib::ControlFlow::Continue,
            Err(_) => {
                if let Some(cb) = cb_opt.take() {
                    cb(Err(CONNECTING_STOPPED.to_string()));
                }
                glib::ControlFlow::Break
            }
        });
    }

    pub fn join_with_pairing_code<
        FStep: Fn(JoinStep) + 'static,
        FResult: FnOnce(Result<SyncPersistence, String>) + 'static,
    >(
        &self,
        server_address: String,
        pairing_code: String,
        provider: SyncProvider,
        on_step: FStep,
        on_result: FResult,
    ) {
        if let Some(prev) = self.pairing_join_task.borrow_mut().take() {
            prev.abort();
        }
        let device_id = self.settings.borrow().device_id();
        let device_name = self.settings.borrow().device_name.clone();
        let client_id = self.settings.borrow().cloudflare_client_id.clone();
        let (step_tx, mut step_rx) = tokio::sync::mpsc::unbounded_channel();
        let (done_tx, mut done_rx) = tokio::sync::oneshot::channel();
        let handle = self.runtime.spawn(async move {
            let client = match SyncClient::new(&server_address, provider, client_id) {
                Ok(client) => client,
                Err(err) => {
                    let _ = done_tx.send(Err(err.to_string()));
                    return;
                }
            };
            let req = match SyncSession::start_pairing_join(&client, &pairing_code, &device_name).await {
                Ok(r) => r,
                Err(err) => {
                    let _ = done_tx.send(Err(err.to_string()));
                    return;
                }
            };
            let first_step = if is_pairing2(req.capability) {
                JoinStep::Waiting { expires: req.expires }
            } else {
                JoinStep::Type {
                    code: req.confirmation.clone(),
                    expires: req.expires,
                }
            };
            let _ = step_tx.send(first_step);
            let mut digits_shown = false;

            loop {
                if now_unix_seconds() >= req.expires {
                    let _ = done_tx.send(Err(
                        "Pairing timed out before approval — start pairing again".to_string(),
                    ));
                    return;
                }
                tokio::time::sleep(Duration::from_secs(PAIRING_POLL_INTERVAL_SECONDS)).await;
                match SyncSession::poll_pairing_join(&client, &req, device_id, device_name.clone()).await {
                    Ok(PairingJoin::Joined(session)) => {
                        match persistence_of_stored_seed(
                            secret_store::store_seed(
                                session.server_address(),
                                &session.account_id_hex(),
                                &session.keys.chain,
                            )
                            .await,
                        ) {
                            Ok(persistence) => {
                                let _ = done_tx.send(Ok((*session, persistence)));
                            }
                            Err(err) => {
                                let _ = done_tx.send(Err(err));
                            }
                        }
                        return;
                    }
                    Ok(PairingJoin::Check(digits)) => {
                        if !digits_shown {
                            digits_shown = true;
                            let _ = step_tx.send(JoinStep::Compare {
                                digits,
                                expires: req.expires,
                            });
                        }
                    }
                    Ok(PairingJoin::Waiting) => {}
                    Err(SyncError::Api(api)) if !api.is_fatal_sync() => {}
                    Err(SyncError::Api(
                        crate::sync::client::SyncApiError::Http(_)
                        | crate::sync::client::SyncApiError::Unreachable,
                    )) => {}
                    Err(err) => {
                        let _ = done_tx.send(Err(err.to_string()));
                        return;
                    }
                }
            }
        });
        *self.pairing_join_task.borrow_mut() = Some(handle);

        glib::timeout_add_local(Duration::from_millis(50), move || loop {
            match step_rx.try_recv() {
                Ok(step) => on_step(step),
                Err(tokio::sync::mpsc::error::TryRecvError::Empty) => {
                    return glib::ControlFlow::Continue;
                }
                Err(tokio::sync::mpsc::error::TryRecvError::Disconnected) => {
                    return glib::ControlFlow::Break;
                }
            }
        });

        let this = self.clone();
        let mut res_cb = Some(on_result);
        glib::timeout_add_local(Duration::from_millis(200), move || match done_rx.try_recv() {
            Ok(Ok((session, persistence))) => {
                let _ = this.pairing_join_task.borrow_mut().take();
                this.install_sync_session(session, persistence.clone());
                if let Some(cb) = res_cb.take() {
                    cb(Ok(persistence));
                }
                glib::ControlFlow::Break
            }
            Ok(Err(err)) => {
                let _ = this.pairing_join_task.borrow_mut().take();
                if let Some(cb) = res_cb.take() {
                    cb(Err(err));
                }
                glib::ControlFlow::Break
            }
            Err(tokio::sync::oneshot::error::TryRecvError::Empty) => glib::ControlFlow::Continue,
            Err(_) => {
                let _ = this.pairing_join_task.borrow_mut().take();
                if let Some(cb) = res_cb.take() {
                    cb(Err(CONNECTING_STOPPED.to_string()));
                }
                glib::ControlFlow::Break
            }
        });
    }

    /// Runs `task` on the runtime and waits for its result on the interface thread. `None` when the runtime
    /// stopped before the task finished.
    async fn on_runtime<T, Fut>(&self, task: Fut) -> Option<T>
    where
        T: Send + 'static,
        Fut: Future<Output = T> + Send + 'static,
    {
        let (tx, rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let _ = tx.send(task.await);
        });
        rx.await.ok()
    }

    /// Hides the panel, once a command that kept it open is done.
    fn hide_panel(&self) {
        if let Some(panel) = self.panel.borrow().as_ref() {
            panel.widget().set_visible(false);
        }
    }

    /// Runs `task` on the runtime and hands its result to `on_done` on the interface thread.
    fn run_background<T, Fut, F>(&self, task: Fut, on_done: F)
    where
        T: Send + 'static,
        Fut: Future<Output = T> + Send + 'static,
        F: FnOnce(T) + 'static,
    {
        let (tx, rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let _ = tx.send(task.await);
        });
        glib::spawn_future_local(async move {
            if let Ok(value) = rx.await {
                on_done(value);
            }
        });
    }

    /// The inbox tokens of the account, or None when they cannot be read.
    pub fn list_inbox_tokens<F: FnOnce(Option<Vec<InboxToken>>) + 'static>(&self, on_done: F) {
        let Some(session) = self.sync_session.borrow().clone() else {
            on_done(None);
            return;
        };
        self.run_background(
            async move { session.list_inbox_tokens().await },
            move |res| match res {
                Ok(tokens) => on_done(Some(tokens)),
                Err(err) => {
                    eprintln!("yank: could not read the inbox tokens: {err}");
                    on_done(None);
                }
            },
        );
    }

    /// Turns "Send to Yank by email" on. The keys it returns are shown once and kept nowhere. None when it failed.
    pub fn turn_on_email<F: FnOnce(Option<EmailKeys>) + 'static>(&self, on_done: F) {
        let Some(session) = self.sync_session.borrow().clone() else {
            on_done(None);
            return;
        };
        self.run_background(
            async move { session.turn_on_email().await },
            move |res| on_done(logged("turn on sending by email", res)),
        );
    }

    /// Turns it off: only the tokens the switch made are removed. False when it failed.
    pub fn turn_off_email<F: FnOnce(bool) + 'static>(&self, on_done: F) {
        let Some(session) = self.sync_session.borrow().clone() else {
            on_done(false);
            return;
        };
        self.run_background(
            async move { session.turn_off_email().await },
            move |res| on_done(logged("turn off sending by email", res).is_some()),
        );
    }

    /// Turns "Save from the browser" on. The send key it returns is shown once and kept nowhere. None when it failed.
    pub fn turn_on_browser_save<F: FnOnce(Option<String>) + 'static>(&self, on_done: F) {
        let Some(session) = self.sync_session.borrow().clone() else {
            on_done(None);
            return;
        };
        self.run_background(
            async move { session.turn_on_browser_save().await },
            move |res| on_done(logged("turn on saving from the browser", res)),
        );
    }

    /// Turns it off. False when it failed.
    pub fn turn_off_browser_save<F: FnOnce(bool) + 'static>(&self, on_done: F) {
        let Some(session) = self.sync_session.borrow().clone() else {
            on_done(false);
            return;
        };
        self.run_background(
            async move { session.turn_off_browser_save().await },
            move |res| on_done(logged("turn off saving from the browser", res).is_some()),
        );
    }

    /// Revokes one inbox token. False when it failed.
    pub fn revoke_token<F: FnOnce(bool) + 'static>(&self, id: String, on_done: F) {
        let Some(session) = self.sync_session.borrow().clone() else {
            on_done(false);
            return;
        };
        self.run_background(
            async move { session.revoke_token(&id).await },
            move |res| on_done(logged("revoke an inbox token", res).is_some()),
        );
    }

    /// Makes the code this device offers. A server that has pairing 2 gets a code that needs nothing typed.
    pub fn start_add_device_offer<F: FnOnce(Result<PairingOffer, String>) + 'static>(&self, on_done: F) {
        let Some(mut session) = self.sync_session.borrow().clone() else {
            on_done(Err(NOT_CONNECTED_MESSAGE.to_string()));
            return;
        };
        self.run_background(
            async move {
                if let Err(err) = session.refresh_server_info().await {
                    eprintln!("yank: could not read the server's features: {err}");
                }
                session.create_add_device_offer().map_err(|err| err.to_string())
            },
            on_done,
        );
    }

    /// The offer for the code a new device shows, from the link the person pasted. It needs no network.
    pub fn scanned_offer(&self, link: &PairingLink) -> Result<PairingOffer, String> {
        let Some(session) = self.sync_session.borrow().clone() else {
            return Err(NOT_CONNECTED_MESSAGE.to_string());
        };
        session.create_scanned_offer(link).map_err(|err| err.to_string())
    }

    /// The devices that have answered this offer's code, each once.
    pub fn poll_pairing_hellos<F: FnOnce(Result<Vec<PairingHello>, String>) + 'static>(
        &self,
        offer: PairingOffer,
        on_done: F,
    ) {
        let Some(session) = self.sync_session.borrow().clone() else {
            on_done(Err(NOT_CONNECTED_MESSAGE.to_string()));
            return;
        };
        self.run_background(
            async move { session.poll_pairing_hellos(&offer).await.map_err(|err| err.to_string()) },
            on_done,
        );
    }

    /// Answers the device the person picked and returns the six digits to compare with the ones it shows.
    pub fn show_pairing_check<F: FnOnce(Result<String, String>) + 'static>(
        &self,
        offer: PairingOffer,
        hello: PairingHello,
        on_done: F,
    ) {
        let Some(session) = self.sync_session.borrow().clone() else {
            on_done(Err(NOT_CONNECTED_MESSAGE.to_string()));
            return;
        };
        self.run_background(
            async move {
                session
                    .show_pairing_check(&offer, &hello)
                    .await
                    .map_err(|err| err.to_string())
            },
            on_done,
        );
    }

    /// What removing this device will do, as far as the last device list tells.
    pub fn removal_preview(&self, device_id: &str) -> RemovalPreview {
        let held = self.server_devices.borrow();
        let Some((list, _)) = held.as_ref() else {
            return RemovalPreview::default();
        };
        RemovalPreview {
            must_pair_again: list
                .devices
                .iter()
                .filter(|device| !device.current && device.id != device_id && device.wrap_key.is_none())
                .map(|device| device.name.clone())
                .collect(),
        }
    }

    /// Removes a device by changing the account key, then restarts sync on the new key.
    pub fn remove_device<F: FnOnce(RemovalNotice) + 'static>(&self, device_id: String, on_done: F) {
        let Some(mut session) = self.sync_session.borrow().clone() else {
            on_done(RemovalNotice {
                recovery_key: None,
                result: Err(NOT_CONNECTED_MESSAGE.to_string()),
            });
            return;
        };
        let persistence = self
            .sync_persistence
            .borrow()
            .clone()
            .unwrap_or(SyncPersistence::Durable);
        let this = self.clone();
        // The sync worker holds the old key, so it stops until the removal is settled and restarts on the key
        // that is then current.
        drop(self.stop_sync_worker());
        let request = RecoveryRequest::open(&self.recovery_requests);
        self.run_background(
            async move {
                let _request = request;
                if let Err(err) = session.refresh_server_info().await {
                    eprintln!("yank: could not read the server's features: {err}");
                }
                let outcome = session.remove_device(&device_id).await;
                (session, outcome)
            },
            move |(session, outcome)| {
                let result = outcome.result.map_err(|err| err.to_string());
                this.install_sync_session(session, persistence);
                on_done(RemovalNotice {
                    recovery_key: outcome.recovery_key,
                    result,
                });
            },
        );
    }

    /// Approves the new device and watches for its verified device record carrying the request hash.
    pub fn approve_add_device<F: Fn(AddDeviceProgress) + 'static>(
        &self,
        offer: PairingOffer,
        approval: PairingApproval,
        on_progress: F,
    ) -> Option<tokio::task::AbortHandle> {
        let Some(session) = self.sync_session.borrow().clone() else {
            on_progress(AddDeviceProgress::Failed(
                "Not connected to a sync server".to_string(),
            ));
            return None;
        };
        let db_path = database_path();
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let handle = self.runtime.spawn(async move {
            let approved = match &approval {
                PairingApproval::Typed(confirmation) => session
                    .approve_pairing_confirmation(&offer, confirmation, &db_path)
                    .await,
                PairingApproval::Hello(hello) => session
                    .approve_pairing_hello(&offer, hello, &db_path)
                    .await
                    .map(|()| Some(hello.request_hash)),
            };
            let req_hash = match approved {
                Ok(Some(hash)) => hash,
                Ok(None) => {
                    let _ = tx.send(AddDeviceProgress::NoMatchYet);
                    return;
                }
                Err(err) => {
                    let _ = tx.send(AddDeviceProgress::Failed(err.to_string()));
                    return;
                }
            };

            let _ = tx.send(AddDeviceProgress::WaitingForDevice);

            loop {
                if now_unix_seconds() >= offer.expires {
                    let _ = tx.send(AddDeviceProgress::Failed(
                        "Pairing code expired before the new device finished joining".to_string(),
                    ));
                    return;
                }
                match session.poll_pairing_device_joined(&req_hash).await {
                    Ok(Some(device)) => {
                        let _ = tx.send(AddDeviceProgress::Paired(device));
                        return;
                    }
                    Ok(None) => {}
                    Err(SyncError::Api(
                        crate::sync::client::SyncApiError::Http(_)
                        | crate::sync::client::SyncApiError::Unreachable,
                    )) => {}
                    Err(err) => {
                        let _ = tx.send(AddDeviceProgress::Failed(err.to_string()));
                        return;
                    }
                }
                tokio::time::sleep(Duration::from_secs(PAIRING_POLL_INTERVAL_SECONDS)).await;
            }
        });
        let abort_handle = handle.abort_handle();

        let this = self.clone();
        glib::timeout_add_local(Duration::from_millis(120), move || {
            loop {
                match rx.try_recv() {
                    Ok(progress) => {
                        let done = matches!(
                            progress,
                            AddDeviceProgress::NoMatchYet
                                | AddDeviceProgress::Paired(_)
                                | AddDeviceProgress::Failed(_)
                        );
                        if matches!(progress, AddDeviceProgress::Paired(_)) {
                            this.wake_sync();
                        }
                        if matches!(progress, AddDeviceProgress::Failed(_)) {
                            this.check_key_chain_now();
                        }
                        on_progress(progress);
                        if done {
                            return glib::ControlFlow::Break;
                        }
                    }
                    Err(tokio::sync::mpsc::error::TryRecvError::Empty) => {
                        return glib::ControlFlow::Continue;
                    }
                    Err(tokio::sync::mpsc::error::TryRecvError::Disconnected) => {
                        return glib::ControlFlow::Break;
                    }
                }
            }
        });

        Some(abort_handle)
    }

    /// Chooses a value for a setting that syncs. Returns false when it could not be saved.
    pub fn set_synced_field(&self, key: &str, value: serde_json::Value) -> bool {
        match self.storage.borrow().set_synced_field(key, value) {
            Ok(true) => {
                self.wake_sync();
                true
            }
            Ok(false) => {
                eprintln!("yank: the value for {key} is outside what the setting allows");
                false
            }
            Err(err) => {
                eprintln!("yank: could not save the {key} setting: {err}");
                false
            }
        }
    }

    /// Makes the sync worker look for a newer account key now, such as after this device was found to be behind.
    fn check_key_chain_now(&self) {
        if let Some(worker) = self.sync_worker.borrow().as_ref() {
            worker.recheck_keys.store(true, Ordering::SeqCst);
            worker.wake.notify_one();
        }
    }

    pub fn wake_sync(&self) {
        if let Some(worker) = self.sync_worker.borrow().as_ref() {
            worker.wake.notify_one();
        }
    }

    pub fn set_web_client_address(&self, raw: &str) -> Result<String, String> {
        let trimmed = raw.trim();
        let canonical = if trimmed.is_empty() {
            String::new()
        } else {
            let normalized = normalize_server_address(trimmed)
                .map_err(|_| "Enter a valid https address.".to_string())?;
            let stripped = crate::sync::strip_default_port(&normalized);
            let server_address = self
                .sync_session
                .borrow()
                .as_ref()
                .map(|s| s.server_address().to_string())
                .unwrap_or_else(|| self.settings.borrow().sync_server_address.clone());
            if !server_address.trim().is_empty()
                && crate::sync::api_host_covered_by_client(&stripped, &server_address)
            {
                return Err(crate::sync::SEPARATE_WEB_CLIENT_HOST_ERROR.to_string());
            }
            stripped
        };
        self.update_settings(|s| {
            s.web_client_address = canonical.clone();
        });
        Ok(canonical)
    }

    pub fn create_share_link_for_clip(&self, clip: ClipItem) {
        let Some(session) = self.sync_session.borrow().clone() else {
            self.toast_active_window("Connect to a sync server to share links");
            return;
        };
        let configured = self.settings.borrow().web_client_address.trim().to_string();
        // Without an address from an invite link, the server is taken to serve the web client itself.
        let web_client = if configured.is_empty() {
            session.server_address().to_string()
        } else {
            configured
        };
        let generation = self.sync_generation.load(Ordering::SeqCst);
        let tx = self.sync_ui_tx.clone();
        self.runtime.spawn(async move {
            match session.create_share_link(&clip, &web_client).await {
                Ok(link) => {
                    let _ = tx.send(SyncUiMessage::ShareCreated { generation, link });
                }
                Err(err) => {
                    let _ = tx.send(SyncUiMessage::Error {
                        generation,
                        message: format!("Could not create share link: {err}"),
                    });
                }
            }
        });
    }

    fn install_sync_session(&self, session: SyncSession, persistence: SyncPersistence) {
        self.install_sync_session_with(session, persistence, true);
    }

    fn install_sync_session_with(
        &self,
        session: SyncSession,
        persistence: SyncPersistence,
        start_worker: bool,
    ) {
        let scope = session.account_scope();
        let switched = match self.storage.borrow().prepare_account_scope(&scope) {
            Ok(switched) => switched,
            Err(err) => {
                let message = format!("Could not use the sync account: {err}");
                eprintln!("yank: {message}");
                self.toast_active_window(&message);
                return;
            }
        };
        drop(self.stop_sync_worker());
        self.sync_notice.set(None);
        if switched {
            self.forget_account_listings();
            self.refresh_clip_history();
        }

        if let SyncPersistence::SessionOnly(_) = &persistence {
            secret_store::mark_session_only(session.server_address());
        }

        // Persist the verified server address and account ID only after connection succeeds.
        let verified_addr = session.server_address().to_string();
        let verified_account = session.account_id_hex();
        let pending_setup = session.pending_setup;
        self.update_settings(|s| {
            s.sync_mode = SyncMode::SelfHosted;
            s.sync_providers.insert(verified_addr.clone(), session.client.provider());
            s.sync_server_address = verified_addr;
            s.sync_account_id_hex = verified_account;
            s.pending_account_creation = false;
            s.pending_setup = pending_setup;
            if start_worker {
                s.sync_stopped.clear();
            }
        });

        *self.sync_session.borrow_mut() = Some(session.clone());
        *self.sync_persistence.borrow_mut() = Some(persistence.clone());
        self.load_unsaved_recovery();
        if !start_worker {
            self.refresh_lan_service();
            return;
        }

        let generation = self.sync_generation.fetch_add(1, Ordering::SeqCst) + 1;
        let db_path = database_path();
        let tx = self.sync_ui_tx.clone();
        let wake = Arc::new(tokio::sync::Notify::new());
        let wake_worker = wake.clone();
        let recheck_keys = Arc::new(AtomicBool::new(false));
        let recheck_keys_worker = recheck_keys.clone();
        let active_gen = self.sync_generation.clone();
        let recovery = self.recovery_requests.clone();

        let handle = self.runtime.spawn(async move {
            run_sync_worker(session, db_path, tx, wake_worker, recheck_keys_worker, active_gen, recovery, generation).await;
        });

        *self.sync_worker.borrow_mut() = Some(SyncWorkerHandle { handle, wake, recheck_keys });
        self.refresh_lan_service();
    }

    /// Saves text under a name and an optional keyword. Without a prefill the dialog asks for the text too.
    pub fn open_save_dialog(&self, prefill: Option<(String, String)>) {
        let dialog = adw::Dialog::builder()
            .title(if prefill.is_some() { "Save clip" } else { "New Saved item" })
            .content_width(SAVE_DIALOG_WIDTH)
            .build();

        let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        let header = adw::HeaderBar::new();
        header.set_show_start_title_buttons(false);
        header.set_show_end_title_buttons(false);

        let cancel_btn = gtk4::Button::with_label("Cancel");
        {
            let dlg = dialog.clone();
            cancel_btn.connect_clicked(move |_| {
                dlg.close();
            });
        }
        header.pack_start(&cancel_btn);

        let save_btn = gtk4::Button::with_label("Save");
        save_btn.add_css_class("suggested-action");
        save_btn.add_css_class("yank-primary-btn");
        save_btn.set_sensitive(false);
        header.pack_end(&save_btn);
        wrapper.append(&header);

        let form = gtk4::Box::new(gtk4::Orientation::Vertical, 12);
        form.set_margin_top(16);
        form.set_margin_bottom(20);
        form.set_margin_start(20);
        form.set_margin_end(20);

        let fields_group = adw::PreferencesGroup::new();
        let title_entry = adw::EntryRow::builder().title("Name").build();
        let keyword_entry = adw::EntryRow::builder().title("Keyword").build();
        fields_group.add(&title_entry);
        fields_group.add(&keyword_entry);
        form.append(&fields_group);

        let keyword_help = gtk4::Label::new(None);
        keyword_help.add_css_class("dim-label");
        keyword_help.set_xalign(0.0);
        keyword_help.set_visible(false);
        form.append(&keyword_help);
        {
            let help = keyword_help.clone();
            keyword_entry.connect_changed(move |entry| {
                let keyword = entry.text().trim().trim_start_matches(';').to_string();
                help.set_visible(!keyword.is_empty());
                help.set_text(&format!("Type ;{keyword} in Yank to paste it."));
            });
        }

        let content_view = gtk4::TextView::builder()
            .wrap_mode(gtk4::WrapMode::WordChar)
            .height_request(SAVE_DIALOG_TEXT_HEIGHT)
            .top_margin(8)
            .bottom_margin(8)
            .left_margin(8)
            .right_margin(8)
            .build();
        content_view.update_property(&[gtk4::accessible::Property::Label("Text")]);
        if let Some((name, body)) = &prefill {
            title_entry.set_text(name);
            content_view.buffer().set_text(body);
        } else {
            let frame = gtk4::Frame::new(None);
            frame.set_child(Some(&content_view));
            form.append(&frame);
        }

        let update_save_state = {
            let t_e = title_entry.clone();
            let c_v = content_view.clone();
            let s_b = save_btn.clone();
            Rc::new(move || {
                let has_title = !t_e.text().trim().is_empty();
                let buf = c_v.buffer();
                let has_content = !buf
                    .text(&buf.start_iter(), &buf.end_iter(), false)
                    .trim()
                    .is_empty();
                s_b.set_sensitive(has_title && has_content);
            })
        };
        {
            let update = update_save_state.clone();
            title_entry.connect_changed(move |_| update());
        }
        {
            let update = update_save_state.clone();
            content_view.buffer().connect_changed(move |_| update());
        }
        update_save_state();

        {
            let this = self.clone();
            let t_e = title_entry;
            let k_e = keyword_entry;
            let c_v = content_view;
            let dlg = dialog.clone();
            save_btn.connect_clicked(move |_| {
                let title = t_e.text().trim().to_string();
                let keyword_raw = k_e.text().trim().trim_start_matches(';').to_string();
                let keyword = (!keyword_raw.is_empty()).then_some(keyword_raw);
                let buf = c_v.buffer();
                let content = buf
                    .text(&buf.start_iter(), &buf.end_iter(), false)
                    .to_string();
                if title.is_empty() || content.trim().is_empty() {
                    return;
                }
                let snippet = SnippetItem::new(title, keyword, content);
                if let Err(err) = this.storage.borrow().upsert_snippet(&snippet) {
                    eprintln!("yank: could not save to Saved: {err}");
                    this.toast_active_window(&format!("Could not save: {err}"));
                } else {
                    this.wake_sync();
                    this.refresh_clip_history();
                    this.toast_active_window("Saved");
                }
                dlg.close();
            });
        }

        wrapper.append(&form);
        dialog.set_child(Some(&wrapper));

        let parent = self.active_parent_widget();
        dialog.present(parent.as_ref());
    }

    /// Says what a command did: as a toast when a Yank window is open, otherwise as a desktop notification.
    pub fn tell(&self, message: &str) {
        let panel_open = self
            .panel
            .borrow()
            .as_ref()
            .is_some_and(|panel| panel.widget().is_visible());
        if panel_open || self.preferences_dialog.borrow().is_some() {
            self.toast_active_window(message);
            return;
        }
        let note = gio::Notification::new("Yank");
        note.set_body(Some(message));
        self.app.send_notification(Some(RESULT_NOTIFICATION_ID), &note);
    }

    fn toast_active_window(&self, msg: &str) {
        if let Some(panel) = self.panel.borrow().as_ref()
            && panel.widget().is_visible()
        {
            panel.show_toast(msg);
            return;
        }
        if let Some(dlg) = self.preferences_dialog.borrow().as_ref() {
            dlg.add_toast(adw::Toast::new(msg));
            return;
        }
        if let Some(fr) = self.first_run.borrow().as_ref() {
            fr.show_toast(msg);
        }
    }
}

fn persistence_of_stored_seed(
    result: Result<(), secret_store::SecretStoreError>,
) -> Result<SyncPersistence, String> {
    match result {
        Ok(()) => Ok(SyncPersistence::Durable),
        Err(secret_store::SecretStoreError::Superseded) => Err(
            "Sync was disconnected before the account key was saved.".to_string(),
        ),
        Err(err) => Ok(SyncPersistence::SessionOnly(err.to_string())),
    }
}

fn pass_outcome(err: &SyncError) -> Option<PassOutcome> {
    let SyncError::Api(api) = err else {
        return None;
    };
    if api.stops_account() {
        return Some(PassOutcome::Retired {
            kind: ACCOUNT_GONE.to_string(),
        });
    }
    if api.requires_separate_sign_in() {
        return Some(PassOutcome::Oidc(err.to_string()));
    }
    if api.is_fatal_sync() {
        return Some(PassOutcome::Pause);
    }
    None
}

fn report_pass_end(
    tx: &tokio::sync::mpsc::UnboundedSender<SyncUiMessage>,
    generation: u64,
    err: &SyncError,
) -> PassAction {
    match pass_outcome(err) {
        Some(PassOutcome::Retired { kind }) => {
            eprintln!("yank: the server ended this account: {err}");
            let _ = tx.send(SyncUiMessage::AccountHeld { generation, kind });
            PassAction::Return
        }
        Some(PassOutcome::Oidc(text)) => {
            eprintln!("yank: sync needs a separate sign-in: {text}");
            let _ = tx.send(SyncUiMessage::SignInNeeded { generation });
            PassAction::Return
        }
        Some(PassOutcome::Pause) => PassAction::Pause,
        None => PassAction::Continue,
    }
}

/// The recovery key shown for a new account: its own, kept on the server as recovery data, or the first key
/// of the account when the server cannot keep one.
async fn new_account_recovery_key(session: &SyncSession) -> String {
    if !session.server_info.rotates_keys() {
        return session.recovery_key();
    }
    match session.establish_recovery().await {
        Ok(recovery) => encode_recovery_key(&recovery),
        Err(err) => {
            eprintln!("yank: could not set up a separate recovery key: {err}");
            session.recovery_key()
        }
    }
}

/// The requests that set up or replace recovery data. The generation changes whenever one starts or ends, so a
/// device list can tell that it was fetched around one.
#[derive(Default)]
struct RecoveryActivity {
    open: AtomicUsize,
    generation: AtomicU64,
}

impl RecoveryActivity {
    fn in_flight(&self) -> bool {
        self.open.load(Ordering::SeqCst) > 0
    }

    fn generation(&self) -> u64 {
        self.generation.load(Ordering::SeqCst)
    }
}

/// Marks one such request as in flight until it is dropped.
struct RecoveryRequest(Arc<RecoveryActivity>);

impl RecoveryRequest {
    fn open(activity: &Arc<RecoveryActivity>) -> Self {
        activity.open.fetch_add(1, Ordering::SeqCst);
        activity.generation.fetch_add(1, Ordering::SeqCst);
        Self(activity.clone())
    }
}

impl Drop for RecoveryRequest {
    fn drop(&mut self) {
        self.0.open.fetch_sub(1, Ordering::SeqCst);
        self.0.generation.fetch_add(1, Ordering::SeqCst);
    }
}

/// The result of an inbox token request, or None after the failure has been written to the log. The person is
/// told in the same words whatever the server said.
fn logged<T>(what: &str, res: Result<T, SyncError>) -> Option<T> {
    match res {
        Ok(value) => Some(value),
        Err(err) => {
            eprintln!("yank: could not {what}: {err}");
            None
        }
    }
}

async fn run_enroll(
    tx: tokio::sync::mpsc::UnboundedSender<EnrollNote>,
    norm: String,
    client: Result<SyncClient, crate::sync::client::SyncApiError>,
    enrol_token: String,
    device_id: [u8; ID_SIZE],
    device_name: String,
    reuse_account: Option<String>,
) {
    let client = match async {
        let client = client?;
        client.connect_from_form().await?;
        Ok::<_, crate::sync::client::SyncApiError>(client)
    }.await {
        Ok(client) => client,
        Err(err) => {
            let _ = tx.send(EnrollNote::Done(Err(EnrollFailure {
                message: err.to_string(),
                clear_draft: false,
                server: norm,
                account: reuse_account.unwrap_or_default(),
            })));
            return;
        }
    };
    let seed = if let Some(account) = reuse_account.as_deref() {
        match secret_store::load_seed(&norm, account).await {
            Ok(Some(seed)) => seed,
            Ok(None) => {
                let _ = tx.send(EnrollNote::Done(Err(EnrollFailure {
                    message: "Account creation did not finish and the saved key is missing. Disconnect and start again.".to_string(),
                    clear_draft: false,
                    server: norm,
                    account: account.to_string(),
                })));
                return;
            }
            Err(err) => {
                let _ = tx.send(EnrollNote::Done(Err(EnrollFailure {
                    message: format!(
                        "Account creation did not finish ({err}). Try again to continue."
                    ),
                    clear_draft: false,
                    server: norm,
                    account: account.to_string(),
                })));
                return;
            }
        }
    } else {
        random_bytes::<SEED_SIZE>().to_vec()
    };
    let keys = match derive_account_keys(&seed) {
        Ok(keys) => keys,
        Err(err) => {
            let _ = tx.send(EnrollNote::Done(Err(EnrollFailure {
                message: err.to_string(),
                clear_draft: false,
                server: norm,
                account: String::new(),
            })));
            return;
        }
    };
    let account = keys.account_header();
    if let Some(expected) = reuse_account.as_deref()
        && expected != account
    {
        let _ = tx.send(EnrollNote::Done(Err(EnrollFailure {
            message: "Account creation did not finish and the saved key does not match this account. Disconnect and start again.".to_string(),
            clear_draft: false,
            server: norm,
            account: expected.to_string(),
        })));
        return;
    }
    let persistence = match secret_store::store_seed(&norm, &account, &seed).await {
        Ok(()) => SyncPersistence::Durable,
        Err(secret_store::SecretStoreError::Superseded) => {
            let _ = tx.send(EnrollNote::Done(Err(EnrollFailure {
                message: "Sync was disconnected before the account key was saved.".to_string(),
                clear_draft: false,
                server: norm,
                account,
            })));
            return;
        }
        Err(err) => {
            secret_store::mark_session_only(&norm);
            SyncPersistence::SessionOnly(err.to_string())
        }
    };
    let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
    if tx
        .send(EnrollNote::Draft {
            server: norm.clone(),
            account: account.clone(),
            ack: ack_tx,
        })
        .is_err()
        || ack_rx.await.is_err()
    {
        return;
    }
    let mut session = match SyncSession::create_new_account(
        client,
        &enrol_token,
        device_id,
        device_name,
        &seed,
    )
    .await
    {
        Ok(session) => session,
        Err(err) => {
            let clear = matches!(&err, SyncError::Api(api) if api.refuses_new_account());
            let _ = tx.send(EnrollNote::Done(Err(EnrollFailure {
                message: err.to_string(),
                clear_draft: clear,
                server: norm,
                account,
            })));
            return;
        }
    };
    let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
    if tx
        .send(EnrollNote::Accepted {
            account: account.clone(),
            ack: ack_tx,
        })
        .is_err()
        || ack_rx.await.is_err()
    {
        return;
    }
    let recovery = new_account_recovery_key(&session).await;
    if !session.pending_setup {
        match session.complete_account_setup().await {
            Ok(()) => {}
            Err(err) => {
                session.pending_setup = true;
                match pass_outcome(&err) {
                    Some(PassOutcome::Retired { kind }) => {
                        eprintln!("yank: the server ended this account during setup: {err}");
                        let _ = tx.send(EnrollNote::Done(Ok(EnrollSuccess {
                            session,
                            recovery,
                            persistence,
                            start_worker: false,
                            hold: Some(kind),
                            notice: None,
                        })));
                        return;
                    }
                    Some(PassOutcome::Oidc(text)) => {
                        eprintln!("yank: sync needs a separate sign-in: {text}");
                        let _ = tx.send(EnrollNote::Done(Ok(EnrollSuccess {
                            session,
                            recovery,
                            persistence,
                            start_worker: false,
                            hold: None,
                            notice: Some(SyncNotice::SignInRequired),
                        })));
                        return;
                    }
                    _ => {
                        eprintln!("yank: account was accepted but setup did not finish: {err}");
                    }
                }
            }
        }
    }
    let _ = tx.send(EnrollNote::Done(Ok(EnrollSuccess {
        session,
        recovery,
        persistence,
        start_worker: true,
        hold: None,
        notice: None,
    })));
}

async fn run_sync_worker(
    mut session: SyncSession,
    db_path: PathBuf,
    tx: tokio::sync::mpsc::UnboundedSender<SyncUiMessage>,
    wake: Arc<tokio::sync::Notify>,
    recheck_keys: Arc<AtomicBool>,
    active_gen: Arc<AtomicU64>,
    recovery: Arc<RecoveryActivity>,
    my_gen: u64,
) {
    let scope = session.account_scope();
    let _ = session.refresh_server_info().await;
    let mut wait_seconds = 0u64;
    let mut inbox_key_registered = false;
    let mut inbox_key_retry_at: Option<Instant> = None;
    let mut inbox_key_failure_logged = false;
    let mut key_chain_check_at: Option<Instant> = None;
    let mut out_of_space_shown = false;

    loop {
        if active_gen.load(Ordering::SeqCst) != my_gen {
            return;
        }

        if session.pending_setup {
            match session.complete_account_setup().await {
                Ok(()) => {
                    session.pending_setup = false;
                    inbox_key_registered = true;
                    let _ = tx.send(SyncUiMessage::SetupFinished { generation: my_gen });
                }
                Err(err) => {
                    if report_pass_end(&tx, my_gen, &err) == PassAction::Return {
                        return;
                    }
                    eprintln!("yank: account setup still pending: {err}");
                    tokio::select! {
                        _ = tokio::time::sleep(Duration::from_secs(SYNC_RECONNECT_BACKOFF_SECONDS)) => {}
                        _ = wake.notified() => {}
                    }
                    wait_seconds = 0;
                    continue;
                }
            }
        }

        if !inbox_key_registered && inbox_key_retry_at.is_none_or(|at| Instant::now() >= at) {
            match session.register_inbox_key().await {
                Ok(()) => {
                    inbox_key_registered = true;
                    inbox_key_retry_at = None;
                    inbox_key_failure_logged = false;
                }
                Err(err) => {
                    if report_pass_end(&tx, my_gen, &err) == PassAction::Return {
                        return;
                    }
                    if !inbox_key_failure_logged {
                        eprintln!("yank: inbox key registration did not finish: {err}");
                        inbox_key_failure_logged = true;
                    }
                    inbox_key_retry_at =
                        Some(Instant::now() + Duration::from_secs(SYNC_POLL_WAIT_SECONDS));
                }
            }
        }

        if recheck_keys.swap(false, Ordering::SeqCst) || key_chain_check_at.is_none_or(|at| Instant::now() >= at) {
            key_chain_check_at = Some(Instant::now() + Duration::from_secs(KEY_CHAIN_CHECK_SECONDS));
            match session.maintain_key_chain().await {
                Ok(true) => {
                    let _ = tx.send(SyncUiMessage::KeysChanged {
                        generation: my_gen,
                        chain: session.keys.chain.clone(),
                    });
                }
                Ok(false) => {}
                Err(err) => {
                    if report_pass_end(&tx, my_gen, &err) == PassAction::Return {
                        return;
                    }
                    eprintln!("yank: account key check did not finish: {err}");
                    if let SyncError::KeyChain(message) = err {
                        let _ = tx.send(SyncUiMessage::Error {
                            generation: my_gen,
                            message: message.to_string(),
                        });
                    }
                }
            }
        }

        let bookmark = match Storage::open(&db_path) {
            Ok(store) => store.get_sync_bookmark(&scope),
            Err(err) => {
                eprintln!("yank: failed to read sync bookmark: {err}");
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_secs(SYNC_RECONNECT_BACKOFF_SECONDS)) => {}
                    _ = wake.notified() => {}
                }
                wait_seconds = 0;
                continue;
            }
        };

        let pull_res = if wait_seconds == 0 {
            Some(session.pull_changes(bookmark, 0, &db_path).await)
        } else {
            tokio::select! {
                res = session.pull_changes(bookmark, wait_seconds, &db_path) => Some(res),
                _ = wake.notified() => None,
            }
        };

        if active_gen.load(Ordering::SeqCst) != my_gen {
            return;
        }

        let mut total_updated = 0usize;
        let mut total_deleted = 0usize;
        let mut library_changed = false;
        let mut total_inbox = 0usize;
        let mut unopenable_inbox = 0usize;
        let mut more = false;

        if let Some(res) = pull_res {
            match res {
                Ok(outcome) => {
                    if active_gen.load(Ordering::SeqCst) != my_gen {
                        return;
                    }
                    more = outcome.more;
                    total_inbox += outcome.inbox_arrivals;
                    unopenable_inbox += outcome.inbox_needs_device;
                    library_changed |= !outcome.snippets.is_empty() || !outcome.saved.is_empty();
                    let devices: Vec<(String, String, String, u64)> = outcome
                        .devices
                        .iter()
                        .map(|d| (d.id_hex.clone(), d.name.clone(), d.platform.clone(), d.changed_at))
                        .collect();
                    // The synced settings go in first. If they cannot be stored the bookmark stays put, and the
                    // settings record comes again on the next pass.
                    match Storage::open(&db_path).and_then(|mut store| {
                        if let Some(remote) = &outcome.retention {
                            store.store_remote_keep_for(
                                &scope,
                                &remote.json,
                                remote.position,
                                remote.days.map(|days| (days, remote.updated_at)),
                            )?;
                        }
                        store.apply_pull_batch(
                            &scope,
                            &outcome.clips,
                            &outcome.snippets,
                            &devices,
                            &outcome.notices,
                            &outcome.saved,
                            &outcome.failed_retries,
                            &[],
                            Some(outcome.next_bookmark),
                        )
                    }) {
                        Ok((u, d)) => {
                            total_updated += u;
                            total_deleted += d;
                        }
                        Err(err) => {
                            eprintln!("yank: failed to commit pulled sync batch: {err}");
                            tokio::select! {
                                _ = tokio::time::sleep(Duration::from_secs(SYNC_RECONNECT_BACKOFF_SECONDS)) => {}
                                _ = wake.notified() => {}
                            }
                            wait_seconds = 0;
                            continue;
                        }
                    }
                }
                Err(err) => {
                    if report_pass_end(&tx, my_gen, &err) == PassAction::Return {
                        return;
                    }
                    eprintln!("yank: could not pull changes, trying again: {err}");
                    tokio::select! {
                        _ = tokio::time::sleep(Duration::from_secs(SYNC_RECONNECT_BACKOFF_SECONDS)) => {}
                        _ = wake.notified() => {}
                    }
                    wait_seconds = 0;
                    continue;
                }
            }
        }

        if active_gen.load(Ordering::SeqCst) != my_gen {
            return;
        }

        let mut halt = false;
        // Retry records whose file download or decryption failed.
        let pending_retries = match Storage::open(&db_path).and_then(|store| store.list_sync_retries(&scope)) {
            Ok(retries) => retries,
            Err(err) => {
                eprintln!("yank: could not read sync retries: {err}");
                halt = true;
                Vec::new()
            }
        };
        if !pending_retries.is_empty() {
            match session.retry_failed_records(&pending_retries, &db_path).await {
                Ok((r_clips, r_snips, r_devs, r_saved, resolved, still_failed)) => {
                    if active_gen.load(Ordering::SeqCst) != my_gen {
                        return;
                    }
                    library_changed |= !r_snips.is_empty() || !r_saved.is_empty();
                    let dev_rows: Vec<(String, String, String, u64)> = r_devs
                        .iter()
                        .map(|d| (d.id_hex.clone(), d.name.clone(), d.platform.clone(), d.changed_at))
                        .collect();
                    match Storage::open(&db_path).and_then(|mut store| store.apply_pull_batch(
                        &scope,
                        &r_clips,
                        &r_snips,
                        &dev_rows,
                        &[],
                        &r_saved,
                        &still_failed,
                        &resolved,
                        None,
                    )) {
                        Ok((u, d)) => {
                            total_updated += u;
                            total_deleted += d;
                        }
                        Err(err) => {
                            eprintln!("yank: could not commit sync retries: {err}");
                            halt = true;
                        }
                    }
                }
                Err(err) => match report_pass_end(&tx, my_gen, &err) {
                    PassAction::Return => return,
                    PassAction::Pause => {
                        eprintln!("yank: sync paused, trying again: {err}");
                        halt = true;
                    }
                    PassAction::Continue => {}
                },
            }
        }

        if active_gen.load(Ordering::SeqCst) != my_gen {
            return;
        }

        // Upload dirty clips, including tombstones, oldest change first.
        let mut upload_errors = 0usize;
        let mut out_of_space = false;
        if !halt {
            let dirty_clips = match Storage::open(&db_path)
                .and_then(|store| store.list_dirty_clip_ids(&scope))
            {
                Ok(ids) => ids,
                Err(err) => {
                    upload_errors += 1;
                    eprintln!("yank: could not load clips for upload: {err}");
                    Vec::new()
                }
            };
            for id in dirty_clips {
                if active_gen.load(Ordering::SeqCst) != my_gen {
                    return;
                }
                if let Err(err) = session.upload_clip(&id, &db_path).await {
                    upload_errors += 1;
                    out_of_space |= err.is_out_of_space();
                    eprintln!("yank: clip upload deferred for {id}: {err}");
                    match report_pass_end(&tx, my_gen, &err) {
                        PassAction::Return => return,
                        PassAction::Pause => {
                            halt = true;
                            break;
                        }
                        PassAction::Continue => {}
                    }
                }
            }
        }

        if !halt && let Err(err) = session.delete_pending_clip_files(&db_path).await {
            upload_errors += 1;
            out_of_space |= err.is_out_of_space();
            eprintln!("yank: deleted clip file cleanup deferred: {err}");
            match report_pass_end(&tx, my_gen, &err) {
                PassAction::Return => return,
                PassAction::Pause => halt = true,
                PassAction::Continue => {}
            }
        }

        if !halt {
            let dirty_snippets = Storage::open(&db_path)
                .and_then(|s| s.list_dirty_snippets())
                .unwrap_or_default();
            for snippet in dirty_snippets {
                if active_gen.load(Ordering::SeqCst) != my_gen {
                    return;
                }
                if let Err(err) = session.upload_snippet(&snippet, &db_path).await {
                    upload_errors += 1;
                    out_of_space |= err.is_out_of_space();
                    eprintln!("yank: snippet upload deferred for {}: {err}", snippet.id);
                    match report_pass_end(&tx, my_gen, &err) {
                        PassAction::Return => return,
                        PassAction::Pause => {
                            halt = true;
                            break;
                        }
                        PassAction::Continue => {}
                    }
                }
            }
        }

        if !halt {
            let now_ms = crate::storage::now_millis();
            if let Err(err) = Storage::open(&db_path).and_then(|store| store.delete_expired_notices(now_ms)) {
                eprintln!("yank: could not delete expired notices: {err}");
            }
            let dirty_notices = Storage::open(&db_path)
                .and_then(|store| store.list_dirty_notices())
                .unwrap_or_else(|err| {
                    eprintln!("yank: could not list notices to send: {err}");
                    Vec::new()
                });
            for dirty in dirty_notices {
                if active_gen.load(Ordering::SeqCst) != my_gen {
                    return;
                }
                if let Err(err) = session.upload_notice(&dirty, &db_path).await {
                    upload_errors += 1;
                    out_of_space |= err.is_out_of_space();
                    eprintln!("yank: notice upload deferred for {}: {err}", dirty.entry.id());
                    match report_pass_end(&tx, my_gen, &err) {
                        PassAction::Return => return,
                        PassAction::Pause => {
                            halt = true;
                            break;
                        }
                        PassAction::Continue => {}
                    }
                }
            }
        }

        if !halt {
            let dirty_saved = Storage::open(&db_path)
                .and_then(|store| store.list_dirty_saved())
                .unwrap_or_else(|err| {
                    eprintln!("yank: could not list Saved items to send: {err}");
                    Vec::new()
                });
            for dirty in dirty_saved {
                if active_gen.load(Ordering::SeqCst) != my_gen {
                    return;
                }
                if let Err(err) = session.upload_saved(&dirty, &db_path).await {
                    upload_errors += 1;
                    out_of_space |= err.is_out_of_space();
                    eprintln!("yank: Saved item upload deferred for {}: {err}", dirty.record.id);
                    match report_pass_end(&tx, my_gen, &err) {
                        PassAction::Return => return,
                        PassAction::Pause => {
                            halt = true;
                            break;
                        }
                        PassAction::Continue => {}
                    }
                }
            }
        }

        if !halt && let Err(err) = session.upload_settings(&db_path).await {
            upload_errors += 1;
            out_of_space |= err.is_out_of_space();
            eprintln!("yank: settings upload deferred: {err}");
            match report_pass_end(&tx, my_gen, &err) {
                PassAction::Return => return,
                PassAction::Pause => halt = true,
                PassAction::Continue => {}
            }
        }

        if active_gen.load(Ordering::SeqCst) != my_gen {
            return;
        }

        // Say once that the account is full; the retries every few seconds stay quiet until it has room again.
        if out_of_space && !out_of_space_shown {
            let _ = tx.send(SyncUiMessage::Error {
                generation: my_gen,
                message: OUT_OF_SPACE_MESSAGE.to_string(),
            });
        }
        out_of_space_shown = out_of_space;

        if halt {
            tokio::select! {
                _ = tokio::time::sleep(Duration::from_secs(SYNC_RECONNECT_BACKOFF_SECONDS)) => {}
                _ = wake.notified() => {}
            }
            wait_seconds = 0;
            continue;
        }

        let recovery_generation = recovery.generation();
        match session.list_devices().await {
            Ok(list) => {
                let _ = tx.send(SyncUiMessage::Devices {
                    generation: my_gen,
                    recovery_generation,
                    list,
                    info: session.server_info.clone(),
                });
            }
            Err(err) => eprintln!("yank: could not read the device list: {err}"),
        }

        let _ = tx.send(SyncUiMessage::PassCompleted {
            generation: my_gen,
            updated: total_updated,
            deleted: total_deleted,
            library_changed,
            inbox: total_inbox,
            unopenable_inbox,
        });

        if upload_errors > 0 {
            tokio::select! {
                _ = tokio::time::sleep(Duration::from_secs(SYNC_RECONNECT_BACKOFF_SECONDS)) => {}
                _ = wake.notified() => {}
            }
            wait_seconds = 0;
        } else {
            wait_seconds = if more { 0 } else { SYNC_POLL_WAIT_SECONDS };
        }
    }
}

pub fn run_application() -> glib::ExitCode {
    let app = adw::Application::builder()
        .application_id(APP_ID)
        .flags(gio::ApplicationFlags::HANDLES_COMMAND_LINE)
        .build();

    app.add_main_option(
        "panel",
        glib::Char::from(b'l'),
        glib::OptionFlags::NONE,
        glib::OptionArg::None,
        "Toggle the Yank panel",
        None,
    );
    // Kept so key bindings made for earlier versions keep working.
    for legacy in ["launcher", "clipboard"] {
        app.add_main_option(
            legacy,
            glib::Char::from(0),
            glib::OptionFlags::NONE,
            glib::OptionArg::None,
            "Same as --panel",
            None,
        );
    }
    app.add_main_option(
        "preferences",
        glib::Char::from(b'p'),
        glib::OptionFlags::NONE,
        glib::OptionArg::None,
        "Open Preferences",
        None,
    );
    app.add_main_option(
        "first-run",
        glib::Char::from(0),
        glib::OptionFlags::NONE,
        glib::OptionArg::None,
        "Open first-run setup",
        None,
    );
    app.add_main_option(
        "background",
        glib::Char::from(0),
        glib::OptionFlags::NONE,
        glib::OptionArg::None,
        "Start in the background",
        None,
    );

    let ctx_slot: Rc<RefCell<Option<AppContext>>> = Rc::new(RefCell::new(None));

    let ctx_startup = ctx_slot.clone();
    app.connect_startup(move |app| {
        let settings = Rc::new(RefCell::new(load_settings()));
        apply_theme();
        install_theme_watchers();

        let storage = match Storage::open(&database_path()) {
            Ok(s) => Rc::new(RefCell::new(s)),
            Err(err) => {
                eprintln!("yank: could not open database: {err}");
                return;
            }
        };
        if let Err(err) = storage.borrow().migrate_pinned_clips() {
            eprintln!("yank: could not move pinned clips into Saved: {err}");
        }
        if let Err(err) = storage.borrow().collect_saved_files() {
            eprintln!("yank: could not clear the files Saved no longer needs: {err}");
        }

        let runtime = Arc::new(
            tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .build()
                .expect("tokio runtime"),
        );

        let clipboard = ClipboardMonitor::new();
        clipboard.attach(storage.clone(), settings.clone());

        let (sync_ui_tx, mut sync_ui_rx) = tokio::sync::mpsc::unbounded_channel();
        let (portal_tx, mut portal_rx) = tokio::sync::mpsc::unbounded_channel();

        let hold = app.hold();

        let ctx = AppContext {
            app: app.clone(),
            settings: settings.clone(),
            storage: storage.clone(),
            clipboard: clipboard.clone(),
            portal_status: Rc::new(RefCell::new(PortalShortcutsStatus::Checking)),
            runtime: runtime.clone(),
            sync_session: Rc::new(RefCell::new(None)),
            sync_persistence: Rc::new(RefCell::new(None)),
            sync_notice: Rc::new(Cell::new(None)),
            speech: Rc::new(RefCell::new(voice::SpeechState::default())),
            reading: Rc::new(RefCell::new(None)),
            server_devices: Rc::new(RefCell::new(None)),
            unsaved_recovery: Rc::new(RefCell::new(None)),
            recovery_requests: Arc::new(RecoveryActivity::default()),
            sync_generation: Arc::new(AtomicU64::new(0)),
            sync_worker: Rc::new(RefCell::new(None)),
            pairing_join_task: Rc::new(RefCell::new(None)),
            prune_timer: Rc::new(RefCell::new(None)),
            clip_delete_timer: Rc::new(RefCell::new(None)),
            sync_ui_tx,
            portal_tx: portal_tx.clone(),
            panel: Rc::new(RefCell::new(None)),
            first_run: Rc::new(RefCell::new(None)),
            preferences_dialog: Rc::new(RefCell::new(None)),
            bg_hold: Rc::new(RefCell::new(Some(hold))),
            enrollment_reserved: Rc::new(Cell::new(false)),
            front_window: Rc::new(RefCell::new(None)),
            keep_awake: Rc::new(RefCell::new(None)),
            awake_hold: Rc::new(RefCell::new(None)),
            window_frames: Rc::new(RefCell::new(HashMap::new())),
            lan: Rc::new(RefCell::new(None)),
        };

        let panel = PanelWindow::new(app, ctx.clone());
        let first_run = FirstRunWindow::new(app, ctx.clone());

        *ctx.panel.borrow_mut() = Some(panel);
        *ctx.first_run.borrow_mut() = Some(first_run);

        {
            let ctx_cap = ctx.clone();
            clipboard.on_clip_captured(move |_clip| {
                ctx_cap.wake_sync();
                ctx_cap.schedule_next_prune();
                ctx_cap.refresh_clip_history();
            });
        }

        {
            let ctx_files = ctx.clone();
            clipboard.on_files_copied(move |paths| {
                for path in &paths {
                    ctx_files.save_file(path, FileOrigin::Copy, false);
                }
            });
        }

        {
            let s = settings.borrow();
            let panel_pref = s.panel_shortcut.clone();
            let commands = available_command_shortcuts(&s);
            let autostart = s.start_at_login;
            let show_tray = s.show_tray_icon;
            runtime.spawn(async move {
                init_portals(panel_pref, commands, autostart, show_tray, portal_tx).await;
            });
        }

        // Reconnect only when a verified (server, account) pair matches a scoped keyring entry.
        {
            let s = settings.borrow().clone();
            if s.pending_account_creation {
                eprintln!("yank: account creation did not finish; connect again to continue");
                ctx.sync_notice.set(Some(SyncNotice::SetupUnfinished));
            } else if s.sync_stopped == TURNING_OFF {
                ctx.disconnect_sync(|| {});
            } else if matches!(s.sync_mode, SyncMode::SelfHosted)
                && !s.sync_server_address.is_empty()
                && !s.sync_account_id_hex.is_empty()
                && let Ok(norm_addr) = normalize_server_address(&s.sync_server_address)
            {
                let provider = s.sync_provider(&norm_addr);
                let expected_account = s.sync_account_id_hex.clone();
                let addr_load = norm_addr.clone();
                let acct_load = expected_account.clone();
                let (seed_tx, mut seed_rx) = tokio::sync::oneshot::channel();
                runtime.spawn(async move {
                    let res = secret_store::load_seed(&addr_load, &acct_load).await;
                    let _ = seed_tx.send(res);
                });
                let ctx_seed = ctx.clone();
                let dev_id = s.device_id();
                let dev_name = s.device_name;
                let pending_setup = s.pending_setup;
                let start_worker = s.sync_stopped != ACCOUNT_GONE;
                glib::timeout_add_local(Duration::from_millis(80), move || match seed_rx.try_recv() {
                    Ok(Ok(Some(seed))) => {
                        let session = SyncClient::reconnect(&norm_addr, provider)
                            .map_err(SyncError::from)
                            .and_then(|client| SyncSession::from_chain(client, &seed, dev_id, dev_name.clone()));
                        match session {
                            Ok(mut session) if session.account_id_hex() == expected_account => {
                                session.pending_setup = pending_setup;
                                if start_worker {
                                    ctx_seed.install_sync_session(session, SyncPersistence::Durable);
                                } else {
                                    ctx_seed.install_sync_session_with(
                                        session,
                                        SyncPersistence::Durable,
                                        false,
                                    );
                                }
                            }
                            Ok(_) => {
                                eprintln!("yank: reconnect required, the stored key does not match the account");
                                ctx_seed.sync_notice.set(Some(SyncNotice::ReconnectRequired));
                            }
                            Err(err) => {
                                eprintln!("yank: reconnect required: {err}");
                                ctx_seed.sync_notice.set(Some(SyncNotice::ReconnectRequired));
                            }
                        }
                        glib::ControlFlow::Break
                    }
                    Ok(Ok(None)) => {
                        eprintln!("yank: reconnect required, the saved account key was not found");
                        ctx_seed.sync_notice.set(Some(SyncNotice::ReconnectRequired));
                        glib::ControlFlow::Break
                    }
                    Ok(Err(err)) => {
                        eprintln!("yank: the keyring is unavailable, sign in again: {err}");
                        ctx_seed.sync_notice.set(Some(SyncNotice::KeyringUnavailable));
                        glib::ControlFlow::Break
                    }
                    Err(tokio::sync::oneshot::error::TryRecvError::Empty) => {
                        glib::ControlFlow::Continue
                    }
                    Err(_) => glib::ControlFlow::Break,
                });
            }
        }

        {
            let ctx_p = ctx.clone();
            glib::timeout_add_local(Duration::from_millis(60), move || {
                while let Ok(event) = portal_rx.try_recv() {
                    match event {
                        PortalEvent::ShortcutActivated(id) => {
                            if id == SHORTCUT_ID_PANEL {
                                ctx_p.panel_key_pressed();
                            } else if id == SHORTCUT_ID_SAVE {
                                ctx_p.run_command(CommandId::Save);
                            } else if let Some(command) = command_for_shortcut(&id) {
                                if command.acts_on_front_window() {
                                    ctx_p.note_front_window();
                                }
                                ctx_p.run_command(command);
                            }
                        }
                        PortalEvent::ShortcutDeactivated(id) => {
                            if id == SHORTCUT_ID_PANEL {
                                ctx_p.panel_key_released();
                            }
                        }
                        PortalEvent::ShortcutsStatus(status) => {
                            *ctx_p.portal_status.borrow_mut() = status.clone();
                            if let Some(fr) = ctx_p.first_run.borrow().as_ref() {
                                fr.apply_portal_status(&status);
                            }
                        }
                        PortalEvent::BackgroundStatus(Err(err)) => {
                            eprintln!("yank: background portal unavailable: {err}");
                        }
                        PortalEvent::BackgroundStatus(Ok(_)) => {}
                        PortalEvent::TrayActivate => ctx_p.toggle_panel(),
                        PortalEvent::TrayTogglePause => {
                            ctx_p.run_command(CommandId::TogglePauseCapture);
                        }
                    }
                }
                glib::ControlFlow::Continue
            });
        }

        {
            let ctx_s = ctx.clone();
            glib::timeout_add_local(Duration::from_millis(80), move || {
                let current_gen = ctx_s.sync_generation.load(Ordering::SeqCst);
                while let Ok(msg) = sync_ui_rx.try_recv() {
                    match msg {
                        SyncUiMessage::PassCompleted {
                            generation,
                            updated,
                            deleted,
                            library_changed,
                            inbox,
                            unopenable_inbox,
                        } => {
                            if generation != current_gen || !ctx_s.has_active_sync() {
                                continue;
                            }
                            ctx_s.adopt_synced_retention();
                            ctx_s.deliver_typed_text();
                            if updated > 0 || deleted > 0 || inbox > 0 || library_changed {
                                ctx_s.schedule_next_prune();
                                ctx_s.refresh_clip_history();
                            }
                            if inbox > 0 {
                                ctx_s.toast_active_window(&format!(
                                    "{inbox} inbox item(s) arrived"
                                ));
                            }
                            if unopenable_inbox > 0 {
                                let notice = if unopenable_inbox == 1 {
                                    "Another device can import an inbox item".to_string()
                                } else {
                                    format!(
                                        "Another device can import {unopenable_inbox} inbox items"
                                    )
                                };
                                ctx_s.toast_active_window(&notice);
                            }
                        }
                        SyncUiMessage::Devices {
                            generation,
                            recovery_generation,
                            list,
                            info,
                        } => {
                            if generation != current_gen || !ctx_s.has_active_sync() {
                                continue;
                            }
                            ctx_s.drop_unsaved_recovery_of_other_key(&list, recovery_generation);
                            *ctx_s.server_devices.borrow_mut() = Some((list, info));
                        }
                        SyncUiMessage::KeysChanged { generation, chain } => {
                            if generation != current_gen || !ctx_s.has_active_sync() {
                                continue;
                            }
                            if let Some(session) = ctx_s.sync_session.borrow_mut().as_mut()
                                && let Err(err) = session.adopt_chain(&chain)
                            {
                                eprintln!("yank: could not take the new account key: {err}");
                            }
                            ctx_s.refresh_lan_service();
                        }
                        SyncUiMessage::ShareCreated { generation, link } => {
                            if generation != current_gen {
                                continue;
                            }
                            if ctx_s.clipboard.copy_text(&link) {
                                let expires = glib::DateTime::now_local()
                                    .and_then(|now| now.add_days(SHARE_LINK_DAYS as i32))
                                    .ok()
                                    .and_then(|date| date.format("%-d %b").ok())
                                    .map(|text| text.to_string())
                                    .unwrap_or_default();
                                ctx_s.toast_active_window(&format!("Link copied · opens once, expires {expires}"));
                            } else {
                                ctx_s.toast_active_window("Could not copy the link");
                            }
                        }
                        SyncUiMessage::Error {
                            generation,
                            message,
                        } => {
                            if generation != current_gen || !ctx_s.has_active_sync() {
                                continue;
                            }
                            ctx_s.toast_active_window(&message);
                        }
                        SyncUiMessage::AccountHeld { generation, kind } => {
                            if generation != current_gen || !ctx_s.has_active_sync() {
                                continue;
                            }
                            ctx_s.update_settings(|s| {
                                s.sync_stopped = kind;
                            });
                            ctx_s.refresh_lan_service();
                        }
                        SyncUiMessage::SignInNeeded { generation } => {
                            if generation != current_gen || !ctx_s.has_active_sync() {
                                continue;
                            }
                            ctx_s.sync_notice.set(Some(SyncNotice::SignInRequired));
                        }
                        SyncUiMessage::SetupFinished { generation } => {
                            if generation != current_gen || !ctx_s.has_active_sync() {
                                continue;
                            }
                            ctx_s.update_settings(|s| s.pending_setup = false);
                        }
                    }
                }
                glib::ControlFlow::Continue
            });
        }

        ctx.install_meeting_actions();
        ctx.quit_when_told_to_stop();
        ctx.follow_focus_for_typing();
        crate::provider::set_enabled(ctx.settings.borrow().speech_provider_on);
        ctx.load_provider_key();
        ctx.start_meeting_services();
        ctx.start_digest();
        ctx.finalize_clip_deletions();
        ctx.prune_expired_clips();
        *ctx_startup.borrow_mut() = Some(ctx);
    });

    let ctx_cmd = ctx_slot;
    app.connect_command_line(move |_app, cmdline| {
        let options = cmdline.options_dict();
        let Some(ctx) = ctx_cmd.borrow().clone() else {
            return glib::ExitCode::FAILURE;
        };

        if options.contains("panel") || options.contains("launcher") || options.contains("clipboard") {
            ctx.toggle_panel();
        } else if options.contains("preferences") {
            ctx.open_preferences(None);
        } else if options.contains("first-run") {
            ctx.show_first_run();
        } else if options.contains("background") {
        } else if !ctx.settings.borrow().first_run_completed {
            ctx.show_first_run();
        } else {
            ctx.show_panel();
        }

        glib::ExitCode::SUCCESS
    });

    app.run()
}

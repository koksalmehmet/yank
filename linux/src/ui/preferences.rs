// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::agent_cli::AgentCli;
use crate::app::{
    AddDeviceProgress, AppContext, JoinStep, ListedDevice, PairingApproval, RecoverySummary, SyncNotice,
    SyncPersistence,
};
use crate::commands::{COMMAND_CATALOGUE, CommandId, PreferencesPageId};
use crate::config::{PANEL_COMMAND, RetentionDays};
use crate::portal::{COMMAND_SHORTCUTS, SHORTCUT_ID_SAVE, command_shortcut_id};
use crate::storage::now_millis;
use crate::sync::crypto::{PairingHello, PairingOffer};
use crate::sync::private::SyncProvider;
use crate::sync::fields::{AUTO_CLEAR_SECONDS, CLEAN_LINKS};
use crate::sync::links::{SyncLink, pairing_link, parse_link, parse_recovery_note, recovery_note};
use crate::sync::models::InboxToken;
use crate::sync::{EmailKeys, now_unix_seconds};
use crate::ui::{
    SETTINGS_ACTION_GROUP, SETTINGS_PAGE_ACTION, SettingsDialogExt, app_tile, format_countdown,
    format_grouped_code, hold_confirm_button, key_cap_group, qr_code_widget, trigger_tokens,
};
use gtk4::gdk;
use gtk4::gio;
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

const SAVE_SETTING_FAILED: &str = "Could not save the setting";
/// What "Empty the clipboard after" offers, in seconds. Zero is off.
const AUTO_CLEAR_CHOICES: [u32; 5] = [0, 30, 60, 300, 3_600];
const SETTINGS_WIDTH: i32 = 808;
const SETTINGS_HEIGHT: i32 = 500;
const SIDEBAR_WIDTH: i32 = 224;
const SIDEBAR_FOOTER: &str = "Istanoz";
const MENU_SPACING: i32 = 2;
const MENU_ROW_SPACING: i32 = 10;
const IDENTITY_NAME: &str = "Yank";
const IDENTITY_WORD: &str = "Trail";
const IDENTITY_SPACING: i32 = 12;
const IDENTITY_WORDS_SPACING: i32 = 2;
const WAITING_FOR_DEVICE: &str = "Waiting for the other device";
const PASTE_LINK_PLACEHOLDER: &str = "Paste link";
const PASTE_LINK_LABEL: &str = "Link the other device shows";
const NOT_A_PAIRING_LINK: &str = "That is not a pairing link.";
const SCANNED_INSTRUCTION: &str = "Pick the other device when it shows up.";
const ADD_DEVICE_SETUP_PAGE: &str = "setup";
const ADD_DEVICE_CHECK_PAGE: &str = "check";
const ADD_DEVICE_QR_SIZE: i32 = 180;
const HELLO_POLL_SECONDS: u64 = 2;
const JOIN_TYPE_TITLE: &str = "Confirmation";
const JOIN_COMPARE_TITLE: &str = "Check that it shows the same number";
const NOT_A_CONNECT_LINK: &str = "That is not an invite link, a pairing link or a saved recovery key.";
const EMAIL_SWITCH_TITLE: &str = "Send to Yank by email";
const NEW_KEY_TITLE: &str = "Make a new recovery key?";
const NEW_KEY_BODY: &str = "The old one stops working.";
const NEW_KEY_ACTION: &str = "Make new key";
const SEPARATE_KEY_TITLE: &str = "Set up a separate recovery key?";
const SEPARATE_KEY_BODY: &str = "Your devices keep working. Yank shows the new key once.";
const SEPARATE_KEY_ACTION: &str = "Set up";
const EMAIL_ON_FAILED: &str = "Could not turn this on. Try again.";
const EMAIL_OFF_FAILED: &str = "Could not turn this off. Try again.";
const EMAIL_OFF_TITLE: &str = "Turn off sending by email?";
const BROWSER_SWITCH_TITLE: &str = "Save from the browser";
const BROWSER_OFF_TITLE: &str = "Turn off saving from the browser?";
const BROWSER_OFF_BODY: &str = "The send key in the extension stops working straight away.";
const EMAIL_OFF_BODY: &str = "The email address and the webhook address stop working straight away.";
/// Yank never keeps what a password manager marks as secret, so the row only says so.
const FORGET_SECRETS_TITLE: &str = "Forget passwords and one-time codes";
const SIGN_IN_NOTICE: &str = "This server needs a separate sign-in, which Yank on Linux cannot do yet.";
const RECONNECT_NOTICE: &str = "Pair this device again to reconnect to your sync server.";
const RECONNECT_ACTION: &str = "Reconnect";
const SETUP_UNFINISHED_NOTICE: &str = "Setting up sync didn't finish.";
const SETUP_UNFINISHED_ACTION: &str = "Connect again";
const KEYRING_NOTICE: &str = "The keyring is unavailable, so Yank cannot reach your sync account.";
const REMOVED_TITLE: &str = "This computer is no longer in the account.";
const REMOVED_DETAIL: &str = "Your clips are still on this computer.";
const TURN_OFF_TITLE: &str = "Turn off sync?";
const TURN_OFF_BODY: &str = "This computer leaves the account. Your clips stay on this computer. To sync again, add it from another device or use your recovery key.";
const REMOVE_DEVICE_BODY: &str = "It stops syncing. Your other devices keep working.";
const RECOVERY_KEY_KEPT: &str = "Your recovery key was made. Save it.";
const INVITE_TITLE: &str = "Connect to your Yank server";
const INVITE_HINT: &str = "Whoever runs the server sends this link. It works once.";
const CLOUDFLARE_HINT: &str = "Leave the link blank to find your Yank Worker. Cloudflare asks for permission to read Workers KV in your account.";
/// Commands that already have a page or a control of their own are not listed again on Commands.
const COMMANDS_WITH_OWN_CONTROL: [CommandId; 5] = [
    CommandId::OpenPreferences,
    CommandId::OpenDevices,
    CommandId::TogglePauseCapture,
    CommandId::ClearClipboardHistory,
    CommandId::Quit,
];

pub fn present_preferences(
    parent: Option<&gtk4::Widget>,
    ctx: &AppContext,
    initial_page: Option<PreferencesPageId>,
) -> adw::Dialog {
    let dialog = adw::Dialog::new();
    dialog.set_title("Yank settings");
    dialog.set_content_width(SETTINGS_WIDTH);
    dialog.set_content_height(SETTINGS_HEIGHT);

    let stack = gtk4::Stack::new();
    stack.set_hexpand(true);
    stack.set_vexpand(true);
    let heading = gtk4::Label::new(None);
    heading.add_css_class("yank-page-title");
    heading.set_xalign(0.0);

    let pages = [
        (PreferencesPageId::General, build_general_page(ctx, &dialog)),
        (PreferencesPageId::History, build_history_page(ctx, &dialog)),
        (PreferencesPageId::Devices, build_devices_page(ctx, &dialog)),
        (PreferencesPageId::Commands, build_commands_page(ctx, &dialog)),
    ];
    let menu = gtk4::Box::new(gtk4::Orientation::Vertical, MENU_SPACING);
    let mut group_leader: Option<gtk4::ToggleButton> = None;
    let mut buttons: Vec<(PreferencesPageId, gtk4::ToggleButton)> = Vec::new();
    for (id, page) in &pages {
        let id = *id;
        stack.add_named(page, Some(id.name()));
        let button = menu_button(id);
        if let Some(leader) = &group_leader {
            button.set_group(Some(leader));
        } else {
            group_leader = Some(button.clone());
        }
        let stack = stack.clone();
        let heading = heading.clone();
        button.connect_toggled(move |button| {
            if button.is_active() {
                stack.set_visible_child_name(id.name());
                heading.set_text(id.title());
            }
        });
        menu.append(&button);
        buttons.push((id, button));
    }

    let sidebar = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    sidebar.add_css_class("yank-sidebar");
    sidebar.set_width_request(SIDEBAR_WIDTH);
    sidebar.append(&identity_block());
    sidebar.append(&menu);
    let footer = gtk4::Label::new(Some(SIDEBAR_FOOTER));
    footer.add_css_class("yank-sidebar-footer");
    footer.set_xalign(0.0);
    footer.set_vexpand(true);
    footer.set_valign(gtk4::Align::End);
    sidebar.append(&footer);

    let main = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    main.set_hexpand(true);
    let header = adw::HeaderBar::new();
    header.add_css_class("flat");
    header.set_show_title(false);
    header.set_show_start_title_buttons(false);
    header.set_show_end_title_buttons(true);
    main.append(&header);
    main.append(&heading);
    main.append(&stack);

    let layout = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
    layout.append(&sidebar);
    layout.append(&main);
    let toast_overlay = adw::ToastOverlay::new();
    toast_overlay.set_child(Some(&layout));
    dialog.set_child(Some(&toast_overlay));

    let select_page = gio::SimpleAction::new(SETTINGS_PAGE_ACTION, Some(glib::VariantTy::STRING));
    select_page.connect_activate(move |_, name| {
        let Some(name) = name.and_then(glib::Variant::str) else {
            return;
        };
        if let Some((_, button)) = buttons.iter().find(|(id, _)| id.name() == name) {
            button.set_active(true);
        }
    });
    let actions = gio::SimpleActionGroup::new();
    actions.add_action(&select_page);
    dialog.insert_action_group(SETTINGS_ACTION_GROUP, Some(&actions));

    dialog.set_visible_page_name(initial_page.unwrap_or(PreferencesPageId::General).name());

    dialog.present(parent);
    if let Some(recovery_key) = ctx.unsaved_recovery_key() {
        show_recovery_key_sheet(&dialog, ctx, &recovery_key);
    }
    dialog
}

fn menu_button(id: PreferencesPageId) -> gtk4::ToggleButton {
    let icon = gtk4::Image::from_icon_name(id.icon_name());
    let label = gtk4::Label::new(Some(id.title()));
    let content = gtk4::Box::new(gtk4::Orientation::Horizontal, MENU_ROW_SPACING);
    content.append(&icon);
    content.append(&label);
    let button = gtk4::ToggleButton::new();
    button.set_child(Some(&content));
    button.add_css_class("flat");
    button.add_css_class("yank-menu-row");
    button
}

fn identity_block() -> gtk4::Box {
    let name = gtk4::Label::new(Some(IDENTITY_NAME));
    name.add_css_class("yank-identity-name");
    name.set_xalign(0.0);
    let word = gtk4::Label::new(Some(IDENTITY_WORD));
    word.add_css_class("yank-identity-word");
    word.set_xalign(0.0);
    let words = gtk4::Box::new(gtk4::Orientation::Vertical, IDENTITY_WORDS_SPACING);
    words.set_valign(gtk4::Align::Center);
    words.append(&name);
    words.append(&word);

    let block = gtk4::Box::new(gtk4::Orientation::Horizontal, IDENTITY_SPACING);
    block.add_css_class("yank-identity");
    block.append(&app_tile());
    block.append(&words);
    block
}

fn page_for(id: PreferencesPageId) -> adw::PreferencesPage {
    adw::PreferencesPage::builder()
        .name(id.name())
        .title(id.title())
        .icon_name(id.icon_name())
        .build()
}

fn build_general_page(ctx: &AppContext, dialog: &adw::Dialog) -> adw::PreferencesPage {
    let page = page_for(PreferencesPageId::General);

    let keys_group = adw::PreferencesGroup::new();
    let portal_status = ctx.portal_status.borrow().clone();
    let key_sub = match portal_status.panel_trigger() {
        Some(_) => String::new(),
        None => "Set in system keyboard shortcuts".to_string(),
    };
    let yank_key_row = adw::ActionRow::builder()
        .title("Yank key")
        .subtitle(&key_sub)
        .build();
    if let Some(trigger) = portal_status.panel_trigger() {
        let tokens = trigger_tokens(trigger);
        if !tokens.is_empty() {
            yank_key_row.add_suffix(&key_cap_group(&tokens));
        }
    }
    let copy_command = gtk4::Button::from_icon_name("edit-copy-symbolic");
    copy_command.add_css_class("flat");
    copy_command.set_valign(gtk4::Align::Center);
    copy_command.set_tooltip_text(Some(&format!("Copy command: {PANEL_COMMAND}")));
    copy_command.update_property(&[gtk4::accessible::Property::Label("Copy the Yank command")]);
    {
        let ctx_c = ctx.clone();
        let dlg = dialog.downgrade();
        copy_command.connect_clicked(move |_| {
            let msg = if ctx_c.clipboard.copy_text(PANEL_COMMAND) {
                "Copied"
            } else {
                "Could not copy the command"
            };
            if let Some(dlg) = dlg.upgrade() {
                dlg.add_toast(adw::Toast::new(msg));
            }
        });
    }
    yank_key_row.add_suffix(&copy_command);
    keys_group.add(&yank_key_row);

    let save_trigger = portal_status.trigger(SHORTCUT_ID_SAVE);
    let save_key_row = adw::ActionRow::builder()
        .title("Save key")
        .subtitle(if save_trigger.is_some() { "Saves what is selected" } else { "Set in system keyboard shortcuts" })
        .build();
    if let Some(trigger) = save_trigger {
        let tokens = trigger_tokens(trigger);
        if !tokens.is_empty() {
            save_key_row.add_suffix(&key_cap_group(&tokens));
        }
    }
    keys_group.add(&save_key_row);

    let setup_row = adw::ButtonRow::builder().title("Change key…").build();
    {
        let ctx_f = ctx.clone();
        let dlg = dialog.downgrade();
        setup_row.connect_activated(move |_| {
            if let Some(dlg) = dlg.upgrade() {
                dlg.close();
            }
            ctx_f.run_command(CommandId::OpenFirstRun);
        });
    }
    keys_group.add(&setup_row);
    page.add(&keys_group);

    let startup_group = adw::PreferencesGroup::new();
    let autostart = adw::SwitchRow::builder()
        .title("Open at login")
        .active(ctx.settings.borrow().start_at_login)
        .build();
    {
        let ctx_s = ctx.clone();
        autostart.connect_active_notify(move |row| {
            ctx_s.update_settings(|s| s.start_at_login = row.is_active());
            ctx_s.request_background_permission(row.is_active());
        });
    }
    startup_group.add(&autostart);

    let tray_row = adw::SwitchRow::builder()
        .title("Show in top bar")
        .subtitle("Takes effect next time Yank starts")
        .active(ctx.settings.borrow().show_tray_icon)
        .build();
    {
        let ctx_s = ctx.clone();
        tray_row.connect_active_notify(move |row| {
            ctx_s.update_settings(|s| s.show_tray_icon = row.is_active());
        });
    }
    startup_group.add(&tray_row);
    page.add(&startup_group);
    crate::ui::speech::add_speech_groups(&page, ctx, dialog);

    page
}

/// The agent Yank may ask for answers. Yank runs the person's own command and stores no key for it.
/// `on_chosen` runs once a choice is in effect.
fn build_agent_group(
    ctx: &AppContext,
    dialog: &adw::Dialog,
    on_chosen: Rc<dyn Fn()>,
) -> adw::PreferencesGroup {
    let group = adw::PreferencesGroup::new();
    let choices: [Option<AgentCli>; 3] = [None, Some(AgentCli::ClaudeCode), Some(AgentCli::Codex)];
    let labels: Vec<&str> = choices.iter().map(|choice| choice.map_or("Off", AgentCli::title)).collect();
    let current = AgentCli::from_program(&ctx.settings.borrow().ai_agent);
    let row = adw::ComboRow::builder()
        .title("Ask your own agent")
        .model(&gtk4::StringList::new(&labels))
        .selected(choices.iter().position(|choice| *choice == current).unwrap_or(0) as u32)
        .build();
    let settled = Rc::new(Cell::new(row.selected()));
    let reverting = Rc::new(Cell::new(false));
    {
        let ctx_c = ctx.clone();
        let dlg = dialog.downgrade();
        row.connect_selected_notify(move |row| {
            if reverting.get() {
                return;
            }
            let Some(choice) = choices.get(row.selected() as usize).copied() else {
                return;
            };
            let (row, settled, reverting, dlg, ctx_c, on_chosen) = (
                row.clone(),
                settled.clone(),
                reverting.clone(),
                dlg.clone(),
                ctx_c.clone(),
                on_chosen.clone(),
            );
            glib::spawn_future_local(async move {
                if ctx_c.choose_agent(choice).await {
                    settled.set(row.selected());
                    on_chosen();
                    return;
                }
                if let (Some(agent), Some(dlg)) = (choice, dlg.upgrade()) {
                    dlg.add_toast(adw::Toast::new(&format!("{} was not found on this computer", agent.title())));
                }
                reverting.set(true);
                row.set_selected(settled.get());
                reverting.set(false);
            });
        });
    }
    group.add(&row);
    group
}

/// The choices for "Keep awake for agents", which is started from the panel.
fn build_keep_awake_group(ctx: &AppContext) -> adw::PreferencesGroup {
    let group = adw::PreferencesGroup::builder().title("While awake").build();

    let lid_row = adw::SwitchRow::builder()
        .title("Keep working with the lid closed, on power")
        .active(ctx.settings.borrow().keep_awake_lid_closed)
        .build();
    {
        let ctx_s = ctx.clone();
        lid_row.connect_active_notify(move |row| {
            ctx_s.update_settings(|s| s.keep_awake_lid_closed = row.is_active());
        });
    }
    group.add(&lid_row);

    let phone_row = adw::SwitchRow::builder()
        .title("Tell my iPhone when it ends or stalls")
        .active(ctx.settings.borrow().keep_awake_tell_phone)
        .build();
    {
        let ctx_s = ctx.clone();
        phone_row.connect_active_notify(move |row| {
            ctx_s.update_settings(|s| s.keep_awake_tell_phone = row.is_active());
        });
    }
    group.add(&phone_row);

    let programs_row = adw::EntryRow::builder()
        .title("Also watch for")
        .text(ctx.settings.borrow().keep_awake_programs.join(", "))
        .show_apply_button(true)
        .build();
    {
        let ctx_s = ctx.clone();
        programs_row.connect_apply(move |row| {
            let programs = program_names(row.text().as_str());
            ctx_s.update_settings(|s| s.keep_awake_programs = programs);
        });
    }
    group.add(&programs_row);
    group
}

/// Program file names from what the person typed, separated by commas or spaces.
fn program_names(text: &str) -> Vec<String> {
    text.split(|c: char| c == ',' || c.is_whitespace())
        .filter(|name| !name.is_empty() && !name.contains('/'))
        .map(str::to_string)
        .collect()
}

fn build_history_page(ctx: &AppContext, dialog: &adw::Dialog) -> adw::PreferencesPage {
    let page = page_for(PreferencesPageId::History);
    let group = adw::PreferencesGroup::new();

    let labels: Vec<&str> = RetentionDays::ALL.iter().map(|choice| choice.label()).collect();
    let initial_retention = ctx.settings.borrow().retention;
    let retention_row = adw::ComboRow::builder()
        .title("Keep clips for")
        .model(&gtk4::StringList::new(&labels))
        .selected(initial_retention.to_index())
        .build();
    {
        let ctx_s = ctx.clone();
        let dlg = dialog.downgrade();
        let prev_ret = Rc::new(Cell::new(initial_retention));
        let suppress = Rc::new(Cell::new(false));
        retention_row.connect_selected_notify(move |row| {
            if suppress.get() {
                return;
            }
            let Some(dlg) = dlg.upgrade() else {
                return;
            };
            let next = RetentionDays::from_index(row.selected());
            let prev = prev_ret.get();
            if next == prev {
                return;
            }
            let affected = match next.max_age_millis() {
                Some(max_age) => {
                    let shorter = prev
                        .max_age_millis()
                        .map(|old_age| max_age < old_age)
                        .unwrap_or(true);
                    if shorter {
                        let cutoff = now_millis().saturating_sub(max_age);
                        match ctx_s.storage.borrow().count_clips_older_than(cutoff) {
                            Ok(count) => count,
                            Err(err) => {
                                eprintln!("yank: could not count expired clips: {err}");
                                suppress.set(true);
                                row.set_selected(prev.to_index());
                                suppress.set(false);
                                dlg.add_toast(adw::Toast::new(&format!(
                                    "Could not count affected clips: {err}"
                                )));
                                return;
                            }
                        }
                    } else {
                        0
                    }
                }
                None => 0,
            };
            if affected == 0 {
                prev_ret.set(next);
                ctx_s.choose_retention(next);
                return;
            }
            let noun = if affected == 1 { "clip" } else { "clips" };
            let scope = if ctx_s.has_active_sync() {
                "on this computer and your synced devices"
            } else {
                "on this computer"
            };
            let body = format!(
                "This permanently deletes {affected} older {noun} {scope}."
            );
            let alert = adw::AlertDialog::new(Some("Keep clips for less time?"), Some(&body));
            alert.add_response("cancel", "Cancel");
            alert.add_response("confirm", "Delete clips");
            alert.set_response_appearance("confirm", adw::ResponseAppearance::Destructive);
            alert.set_default_response(Some("cancel"));
            alert.set_close_response("cancel");
            let ctx_c = ctx_s.clone();
            let row_c = row.clone();
            let prev_c = prev_ret.clone();
            let sup_c = suppress.clone();
            alert.connect_response(None, move |_dlg, response| {
                if response == "confirm" {
                    prev_c.set(next);
                    ctx_c.choose_retention(next);
                } else {
                    sup_c.set(true);
                    row_c.set_selected(prev.to_index());
                    sup_c.set(false);
                }
            });
            alert.present(Some(&dlg));
        });
    }
    group.add(&retention_row);

    let forget_row = adw::ActionRow::builder().title(FORGET_SECRETS_TITLE).use_markup(false).build();
    let forget_state = gtk4::Label::new(Some("On"));
    forget_state.add_css_class("dim-label");
    forget_row.add_suffix(&forget_state);
    group.add(&forget_row);

    let excluded = ctx.settings.borrow().excluded_apps.join(", ");
    let excluded_row = adw::EntryRow::builder()
        .title("Never keep from")
        .text(&excluded)
        .show_apply_button(true)
        .build();
    {
        let ctx_e = ctx.clone();
        let dlg = dialog.downgrade();
        excluded_row.connect_apply(move |row| {
            let parsed: Vec<String> = row
                .text()
                .split(',')
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
            let normalized = parsed.join(", ");
            ctx_e.update_settings(|s| s.excluded_apps = parsed);
            if row.text().as_str() != normalized {
                row.set_text(&normalized);
            }
            if let Some(dlg) = dlg.upgrade() {
                dlg.add_toast(adw::Toast::new("Saved"));
            }
        });
    }
    group.add(&excluded_row);

    let pause_row = adw::SwitchRow::builder()
        .title("Pause")
        .subtitle(ctx.clipboard.status_summary())
        .active(ctx.settings.borrow().capture_paused)
        .build();
    {
        let ctx_s = ctx.clone();
        pause_row.connect_active_notify(move |row| {
            ctx_s.update_settings(|s| s.capture_paused = row.is_active());
        });
    }
    group.add(&pause_row);

    let clear_row = adw::ButtonRow::builder().title("Clear history…").build();
    clear_row.add_css_class("destructive-action");
    {
        let ctx_c = ctx.clone();
        let dlg = dialog.downgrade();
        clear_row.connect_activated(move |_| {
            let Some(dlg) = dlg.upgrade() else {
                return;
            };
            let dlg_toast = dlg.clone();
            ctx_c.confirm_clear_clipboard_history(
                Some(dlg.upcast_ref::<gtk4::Widget>()),
                Some(Rc::new(move |outcome| match outcome {
                    Ok(synced) => {
                        dlg_toast.add_toast(adw::Toast::new(if synced {
                            "History cleared on all devices"
                        } else {
                            "History cleared"
                        }));
                    }
                    Err(msg) => {
                        dlg_toast.add_toast(adw::Toast::new(&msg));
                    }
                })),
            );
        });
    }
    group.add(&clear_row);
    page.add(&group);
    page.add(&build_clipboard_group(ctx, dialog));

    page
}

fn auto_clear_label(seconds: u32) -> String {
    match seconds {
        0 => "Never".to_string(),
        60 => "1 minute".to_string(),
        3_600 => "1 hour".to_string(),
        s if s % 60 == 0 => format!("{} minutes", s / 60),
        s => format!("{s} seconds"),
    }
}

fn build_clipboard_group(ctx: &AppContext, dialog: &adw::Dialog) -> adw::PreferencesGroup {
    let group = adw::PreferencesGroup::new();

    // A time chosen on another device that this list lacks stays in the list, so it shows as chosen.
    let current = ctx.storage.borrow().synced_fields().auto_clear_seconds().unwrap_or(0);
    let mut choices = AUTO_CLEAR_CHOICES.to_vec();
    if !choices.contains(&current) {
        choices.push(current);
        choices.sort_unstable();
    }
    let labels: Vec<String> = choices.iter().map(|seconds| auto_clear_label(*seconds)).collect();
    let label_refs: Vec<&str> = labels.iter().map(String::as_str).collect();
    let selected = choices.iter().position(|seconds| *seconds == current).unwrap_or(0);
    let clear_row = adw::ComboRow::builder()
        .title("Empty the clipboard after")
        .model(&gtk4::StringList::new(&label_refs))
        .selected(selected as u32)
        .build();
    {
        let ctx_c = ctx.clone();
        let dlg = dialog.downgrade();
        clear_row.connect_selected_notify(move |row| {
            let Some(seconds) = choices.get(row.selected() as usize) else {
                return;
            };
            if !ctx_c.set_synced_field(AUTO_CLEAR_SECONDS, serde_json::Value::from(*seconds)) {
                if let Some(dlg) = dlg.upgrade() {
                    dlg.add_toast(adw::Toast::new(SAVE_SETTING_FAILED));
                }
            }
        });
    }
    group.add(&clear_row);

    let clean_row = adw::SwitchRow::builder()
        .title("Clean links when copied")
        .active(ctx.storage.borrow().synced_fields().clean_links())
        .build();
    {
        let ctx_c = ctx.clone();
        let dlg = dialog.downgrade();
        clean_row.connect_active_notify(move |row| {
            if !ctx_c.set_synced_field(CLEAN_LINKS, serde_json::Value::from(row.is_active())) {
                if let Some(dlg) = dlg.upgrade() {
                    dlg.add_toast(adw::Toast::new(SAVE_SETTING_FAILED));
                }
            }
        });
    }
    group.add(&clean_row);
    group
}

/// The keys the desktop gave Yank's commands. `None` when it gave none.
fn build_command_keys_group(ctx: &AppContext) -> Option<adw::PreferencesGroup> {
    let portal_status = ctx.portal_status.borrow().clone();
    let group = adw::PreferencesGroup::builder().title("Command keys").build();
    let mut any = false;
    for (command, _) in COMMAND_SHORTCUTS {
        let Some(trigger) = portal_status.trigger(&command_shortcut_id(command)) else {
            continue;
        };
        let Some(spec) = COMMAND_CATALOGUE.iter().find(|spec| spec.id == command) else {
            continue;
        };
        let tokens = trigger_tokens(trigger);
        if tokens.is_empty() {
            continue;
        }
        let row = adw::ActionRow::builder().title(spec.title).build();
        row.add_suffix(&key_cap_group(&tokens));
        group.add(&row);
        any = true;
    }
    any.then_some(group)
}

fn build_commands_page(ctx: &AppContext, dialog: &adw::Dialog) -> adw::PreferencesPage {
    let page = page_for(PreferencesPageId::Commands);
    let group = adw::PreferencesGroup::new();
    let mut ask_row = None;
    // "Ask" is listed always and shown once an agent is chosen, which can happen on this page.
    for spec in COMMAND_CATALOGUE
        .iter()
        .filter(|spec| (spec.id == CommandId::Ask || spec.id.is_available(&ctx.settings.borrow()))
                && !spec.id.acts_on_front_window()
                && !COMMANDS_WITH_OWN_CONTROL.contains(&spec.id))
    {
        let row = adw::ActionRow::builder().title(spec.title).build();
        if spec.id == CommandId::Ask {
            row.set_visible(spec.id.is_available(&ctx.settings.borrow()));
            ask_row = Some(row.clone());
        }
        let run = gtk4::Button::with_label("Run");
        run.set_valign(gtk4::Align::Center);
        run.update_property(&[gtk4::accessible::Property::Label(&format!("Run {}", spec.title))]);
        let ctx_r = ctx.clone();
        let dlg = dialog.downgrade();
        let command = spec.id;
        run.connect_clicked(move |_| {
            if command == CommandId::OpenFirstRun
                && let Some(dlg) = dlg.upgrade()
            {
                dlg.close();
            }
            ctx_r.run_command(command);
        });
        row.add_suffix(&run);
        group.add(&row);
    }
    let on_chosen: Rc<dyn Fn()> = {
        let ctx = ctx.clone();
        Rc::new(move || {
            if let Some(row) = &ask_row {
                row.set_visible(CommandId::Ask.is_available(&ctx.settings.borrow()));
            }
        })
    };
    page.add(&build_agent_group(ctx, dialog, on_chosen));
    page.add(&group);
    if let Some(keys) = build_command_keys_group(ctx) {
        page.add(&keys);
    }
    page.add(&build_keep_awake_group(ctx));
    page.add(&crate::ui::digest::digest_group(ctx, dialog));
    page
}

fn build_devices_page(ctx: &AppContext, dialog: &adw::Dialog) -> adw::PreferencesPage {
    let page = page_for(PreferencesPageId::Devices);

    let addr_row = adw::ActionRow::builder()
        .title("Server")
        .subtitle(&ctx.settings.borrow().sync_server_address)
        .use_markup(false)
        .build();
    let server_group = adw::PreferencesGroup::new();
    server_group.add(&addr_row);

    let notice_group = adw::PreferencesGroup::new();
    let notice_row = adw::ActionRow::builder().use_markup(false).build();
    notice_row.add_css_class("warning");
    let notice_btn = gtk4::Button::new();
    notice_btn.set_valign(gtk4::Align::Center);
    notice_row.add_suffix(&notice_btn);
    notice_group.add(&notice_row);
    page.add(&notice_group);

    let connect_group = adw::PreferencesGroup::builder()
        .title(INVITE_TITLE)
        .description(INVITE_HINT)
        .build();

    let invite_row = adw::EntryRow::builder().title("Invite link").build();
    connect_group.add(&invite_row);
    let providers = SyncProvider::available();
    let initial_provider = {
        let settings = ctx.settings.borrow();
        if settings.sync_server_address.is_empty() && providers.contains(&SyncProvider::Cloudflare) {
            SyncProvider::Cloudflare
        } else {
            settings.sync_provider(&settings.sync_server_address)
        }
    };
    let labels = providers.iter().copied().map(SyncProvider::label).collect::<Vec<_>>();
    let provider_row = adw::ComboRow::builder()
        .visible(providers.len() > 1)
        .title("Connection")
        .model(&gtk4::StringList::new(&labels))
        .selected(providers.iter().position(|provider| *provider == initial_provider).unwrap_or_default() as u32)
        .build();
    connect_group.add(&provider_row);
    let advanced_row = adw::ExpanderRow::builder().title("Advanced").build();
    let client_id_row = adw::EntryRow::builder()
        .title("Cloudflare device client ID")
        .input_hints(gtk4::InputHints::NO_SPELLCHECK | gtk4::InputHints::NO_EMOJI)
        .build();
    client_id_row.set_text(ctx.settings.borrow().cloudflare_client_id.as_deref().unwrap_or_default());
    advanced_row.add_row(&client_id_row);
    advanced_row.connect_expanded_notify(|row| {
        row.set_subtitle(if row.is_expanded() {
            "Leave the client ID blank to use the default."
        } else {
            ""
        });
    });
    connect_group.add(&advanced_row);
    {
        let providers = providers.clone();
        let connect_group = connect_group.downgrade();
        let advanced_row = advanced_row.clone();
        let update_hint = move |row: &adw::ComboRow| {
            let cloudflare = providers.get(row.selected() as usize) == Some(&SyncProvider::Cloudflare);
            advanced_row.set_visible(cloudflare);
            if let Some(group) = connect_group.upgrade() {
                group.set_description(Some(if cloudflare { CLOUDFLARE_HINT } else { INVITE_HINT }));
            }
        };
        update_hint(&provider_row);
        provider_row.connect_selected_notify(update_hint);
    }
    {
        let providers = providers.clone();
        let provider_row = provider_row.clone();
        let manual_selection = Rc::new(Cell::new(false));
        let setting_detected_provider = Rc::new(Cell::new(false));
        {
            let manual_selection = manual_selection.clone();
            let setting_detected_provider = setting_detected_provider.clone();
            provider_row.connect_selected_notify(move |_| {
                if !setting_detected_provider.get() {
                    manual_selection.set(true);
                }
            });
        }
        invite_row.connect_changed(move |entry| {
            if manual_selection.get() {
                return;
            }
            let text = entry.text();
            let detected = if text.trim().is_empty() {
                initial_provider
            } else if let Some(link) = parse_link(&text) {
                link.preferred_provider().unwrap_or_default()
            } else if let Some(note) = parse_recovery_note(&text) {
                SyncProvider::infer(&note.server_address).unwrap_or_default()
            } else {
                return;
            };
            let index = providers.iter().position(|provider| *provider == detected).unwrap_or_default();
            setting_detected_provider.set(true);
            provider_row.set_selected(index as u32);
            setting_detected_provider.set(false);
        });
    }

    let connect_error_row = adw::ActionRow::builder()
        .title("Could not connect")
        .use_markup(false)
        .visible(false)
        .build();
    connect_error_row.add_css_class("error");
    connect_group.add(&connect_error_row);

    let pair_confirm_row = adw::ActionRow::builder()
        .title("Confirmation")
        .use_markup(false)
        .visible(false)
        .build();
    let pair_confirm_code: Rc<RefCell<String>> = Rc::new(RefCell::new(String::new()));
    let pair_confirm_timer: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
    let copy_confirm_btn = gtk4::Button::with_label("Copy");
    copy_confirm_btn.set_valign(gtk4::Align::Center);
    {
        let ctx_cp = ctx.clone();
        let code_ref = pair_confirm_code.clone();
        let dlg_cp = dialog.downgrade();
        copy_confirm_btn.connect_clicked(move |btn| {
            let code = code_ref.borrow().clone();
            if code.is_empty() {
                return;
            }
            if ctx_cp.clipboard.copy_sensitive_text(&code) {
                btn.set_label("Copied");
                let btn_reset = btn.clone();
                glib::timeout_add_local_once(Duration::from_secs(2), move || {
                    btn_reset.set_label("Copy");
                });
            } else if let Some(dlg) = dlg_cp.upgrade() {
                dlg.add_toast(adw::Toast::new("Could not copy confirmation code"));
            }
        });
    }
    pair_confirm_row.add_suffix(&copy_confirm_btn);
    connect_group.add(&pair_confirm_row);

    let submit_btn = gtk4::Button::with_label("Connect");
    submit_btn.add_css_class("suggested-action");
    submit_btn.add_css_class("yank-primary-btn");
    submit_btn.set_valign(gtk4::Align::Center);
    submit_btn
        .bind_property("sensitive", &provider_row, "sensitive")
        .sync_create()
        .build();
    let submit_row = adw::ActionRow::builder().title("Account").build();
    submit_row.add_suffix(&submit_btn);
    connect_group.add(&submit_row);
    page.add(&connect_group);

    let devices_group = adw::PreferencesGroup::builder().title("Devices").build();
    let device_rows: Rc<RefCell<Vec<adw::ActionRow>>> = Rc::new(RefCell::new(Vec::new()));
    let device_snapshot_key: Rc<RefCell<String>> = Rc::new(RefCell::new(String::new()));

    let add_device_row = adw::ButtonRow::builder().title("Add device").build();
    devices_group.add(&add_device_row);
    page.add(&devices_group);

    let refresh_recovery = build_recovery_group(ctx, dialog, &page);
    let read_tokens = build_tokens_group(ctx, dialog, &page);
    page.add(&server_group);

    let removed_group = adw::PreferencesGroup::new();
    let removed_row = adw::ActionRow::builder()
        .title(REMOVED_TITLE)
        .subtitle(REMOVED_DETAIL)
        .use_markup(false)
        .build();
    removed_row.add_css_class("error");
    removed_group.add(&removed_row);
    let add_again_row = adw::ButtonRow::builder().title("Add this computer again").build();
    removed_group.add(&add_again_row);
    let turn_off_row = adw::ButtonRow::builder().title("Turn off sync").build();
    turn_off_row.add_css_class("destructive-action");
    removed_group.add(&turn_off_row);
    page.add(&removed_group);

    let rebuild_devices: Rc<dyn Fn()> = {
        let ctx_d = ctx.clone();
        let group = devices_group.clone();
        let rows_slot = device_rows.clone();
        let key_slot = device_snapshot_key.clone();
        let add_row = add_device_row.clone();
        let dlg_d = dialog.downgrade();
        Rc::new(move || {
            let listed = ctx_d.listed_devices();
            let stored = ctx_d
                .active_sync_scope()
                .and_then(|scope| ctx_d.storage.borrow().list_devices(&scope).ok())
                .unwrap_or_default();
            let now = glib::real_time() / MICROSECONDS_PER_SECOND;
            let snapshot_key = if let Some(devices) = &listed {
                devices
                    .iter()
                    .map(|d| {
                        format!(
                            "{}|{}|{}|{}|{}",
                            d.id,
                            d.name,
                            d.platform,
                            device_status(d, now),
                            d.can_remove
                        )
                    })
                    .collect::<Vec<_>>()
                    .join("\n")
            } else if stored.is_empty() {
                format!("self:{}", ctx_d.settings.borrow().device_name)
            } else {
                stored
                    .iter()
                    .map(|d| format!("{}|{}", d.name, d.platform))
                    .collect::<Vec<_>>()
                    .join("\n")
            };
            if *key_slot.borrow() == snapshot_key && !rows_slot.borrow().is_empty() {
                return;
            }
            *key_slot.borrow_mut() = snapshot_key;
            let mut existing = rows_slot.borrow_mut();
            for row in existing.drain(..) {
                group.remove(&row);
            }
            group.remove(&add_row);

            if let Some(devices) = listed {
                for dev in devices {
                    let row = adw::ActionRow::builder()
                        .title(&dev.name)
                        .subtitle(device_status(&dev, now))
                        .use_markup(false)
                        .build();
                    if dev.is_this_device {
                        let label = gtk4::Label::new(Some("This computer"));
                        label.add_css_class("dim-label");
                        row.add_suffix(&label);
                    }
                    if dev.can_remove {
                        let remove_btn = gtk4::Button::from_icon_name("user-trash-symbolic");
                        remove_btn.add_css_class("flat");
                        remove_btn.set_valign(gtk4::Align::Center);
                        remove_btn.set_tooltip_text(Some("Remove"));
                        remove_btn.update_property(&[gtk4::accessible::Property::Label(&format!(
                            "Remove {}",
                            dev.name
                        ))]);
                        let ctx_r = ctx_d.clone();
                        let dlg_r = dlg_d.clone();
                        let target = dev.clone();
                        remove_btn.connect_clicked(move |_| {
                            if let Some(dlg) = dlg_r.upgrade() {
                                confirm_device_removal(&dlg, &ctx_r, &target);
                            }
                        });
                        row.add_suffix(&remove_btn);
                    }
                    group.add(&row);
                    existing.push(row);
                }
            } else if stored.is_empty() {
                let this_dev = adw::ActionRow::builder()
                    .title(&ctx_d.settings.borrow().device_name)
                    .subtitle("This computer")
                    .use_markup(false)
                    .build();
                group.add(&this_dev);
                existing.push(this_dev);
            } else {
                for dev in stored {
                    let row = adw::ActionRow::builder()
                        .title(&dev.name)
                        .subtitle(platform_label(&dev.platform))
                        .use_markup(false)
                        .build();
                    group.add(&row);
                    existing.push(row);
                }
            }
            group.add(&add_row);
        })
    };
    rebuild_devices();

    {
        let ctx_add = ctx.clone();
        let dlg = dialog.downgrade();
        let refresh_devs = rebuild_devices.clone();
        add_device_row.connect_activated(move |_| {
            let Some(dlg_sheet) = dlg.upgrade() else {
                return;
            };
            let ctx_sheet = ctx_add.clone();
            let refresh_sheet = refresh_devs.clone();
            ctx_add.start_add_device_offer(move |res| match res {
                Ok(offer) => show_add_device_sheet(&dlg_sheet, &ctx_sheet, offer, refresh_sheet),
                Err(err) => dlg_sheet.add_toast(adw::Toast::new(&err)),
            });
        });
    }

    let apply_notice: Rc<dyn Fn()> = {
        let ctx_n = ctx.clone();
        let group = notice_group.clone();
        let row = notice_row.clone();
        let button = notice_btn.clone();
        Rc::new(move || {
            let (text, action) = match ctx_n.sync_notice() {
                Some(SyncNotice::SignInRequired) => (SIGN_IN_NOTICE, None),
                Some(SyncNotice::ReconnectRequired) => (RECONNECT_NOTICE, Some(RECONNECT_ACTION)),
                Some(SyncNotice::SetupUnfinished) => (SETUP_UNFINISHED_NOTICE, Some(SETUP_UNFINISHED_ACTION)),
                Some(SyncNotice::KeyringUnavailable) => (KEYRING_NOTICE, None),
                None => {
                    group.set_visible(false);
                    return;
                }
            };
            row.set_title(text);
            button.set_visible(action.is_some());
            if let Some(label) = action {
                button.set_label(label);
            }
            group.set_visible(true);
        })
    };

    let apply_sync_visibility: Rc<dyn Fn()> = {
        let ctx_v = ctx.clone();
        let apply_notice = apply_notice.clone();
        let addr_r = addr_row.clone();
        let server_g = server_group.clone();
        let removed_g = removed_group.clone();
        let conn_g = connect_group.clone();
        let dev_g = devices_group.clone();
        let refresh_devs = rebuild_devices.clone();
        let refresh_recovery = refresh_recovery.clone();
        let read_tokens = read_tokens.clone();
        Rc::new(move || {
            let connected = ctx_v.has_active_sync();
            let removed = connected && ctx_v.account_removed();
            apply_notice();
            conn_g.set_visible(!connected);
            dev_g.set_visible(connected && !removed);
            server_g.set_visible(connected);
            removed_g.set_visible(removed);
            refresh_recovery();
            read_tokens();
            if connected {
                addr_r.set_subtitle(&ctx_v.settings.borrow().sync_server_address);
            }
            if connected && !removed {
                refresh_devs();
            }
        })
    };

    {
        let ctx_sub = ctx.clone();
        let invite_r = invite_row.clone();
        let err_r = connect_error_row.clone();
        let confirm_r = pair_confirm_row.clone();
        let copy_confirm_btn = copy_confirm_btn.clone();
        let confirm_code = pair_confirm_code.clone();
        let confirm_timer = pair_confirm_timer.clone();
        let dlg_weak = dialog.downgrade();
        let apply_vis = apply_sync_visibility.clone();
        let busy = Rc::new(Cell::new(false));
        submit_btn.connect_clicked(move |btn| {
            let Some(dlg) = dlg_weak.upgrade() else {
                return;
            };
            if busy.get() {
                return;
            }
            err_r.set_visible(false);
            let pasted = invite_r.text().to_string();
            let provider = providers.get(provider_row.selected() as usize).copied().unwrap_or_default();
            let recovery = parse_recovery_note(&pasted);
            let link = parse_link(&pasted);
            if provider == SyncProvider::Cloudflare
                && (pasted.trim().is_empty() || recovery.is_some() || link.is_some())
            {
                if let Err(err) = ctx_sub.save_cloudflare_client_id(&client_id_row.text()) {
                    err_r.set_subtitle(&err);
                    err_r.set_visible(true);
                    advanced_row.set_expanded(true);
                    client_id_row.grab_focus();
                    return;
                }
                client_id_row.set_text(
                    ctx_sub.settings.borrow().cloudflare_client_id.as_deref().unwrap_or_default(),
                );
            }
            match (recovery, link) {
                (None, Some(SyncLink::Pairing(link))) => {
                    let (server, code) = (link.server_address, link.code);
                    busy.set(true);
                    btn.set_sensitive(false);
                    btn.set_label("Connecting…");
                    let stat_conf = confirm_r.clone();
                    let copy_conf = copy_confirm_btn.clone();
                    let code_slot = confirm_code.clone();
                    let timer_slot = confirm_timer.clone();
                    let btn_done = btn.clone();
                    let busy_done = busy.clone();
                    let err_done = err_r.clone();
                    let stat_done = confirm_r.clone();
                    let timer_done = confirm_timer.clone();
                    let dlg_done = dlg.clone();
                    let vis_done = apply_vis.clone();
                    ctx_sub.join_with_pairing_code(
                        server,
                        code,
                        provider,
                        move |step| show_join_step(&stat_conf, &copy_conf, &code_slot, &timer_slot, step),
                        move |res| {
                            busy_done.set(false);
                            btn_done.set_sensitive(true);
                            btn_done.set_label("Connect");
                            if let Some(prev) = timer_done.borrow_mut().take() {
                                prev.remove();
                            }
                            match res {
                                Ok(SyncPersistence::Durable) => {
                                    stat_done.set_visible(false);
                                    vis_done();
                                    dlg_done.add_toast(adw::Toast::new("Device added"));
                                }
                                Ok(SyncPersistence::SessionOnly(reason)) => {
                                    stat_done.set_visible(false);
                                    vis_done();
                                    dlg_done.add_toast(adw::Toast::new(&format!(
                                        "Paired for this session only — keyring unavailable ({reason})"
                                    )));
                                }
                                Err(err) => {
                                    stat_done.set_visible(false);
                                    err_done.set_subtitle(&err);
                                    err_done.set_visible(true);
                                }
                            }
                        },
                    );
                }
                (None, Some(SyncLink::Invite(invite))) => {
                    busy.set(true);
                    btn.set_sensitive(false);
                    btn.set_label("Connecting…");
                    ctx_sub.enroll_with_invite(
                        invite,
                        provider,
                        false,
                        enrollment_handler(
                            btn,
                            &busy,
                            &err_r,
                            &dlg,
                            &ctx_sub,
                            &apply_vis,
                            "Connect",
                        ),
                    );
                }
                (None, None) if pasted.trim().is_empty() && provider == SyncProvider::Cloudflare => {
                    busy.set(true);
                    btn.set_sensitive(false);
                    btn.set_label("Connecting…");
                    ctx_sub.enroll_with_cloudflare(enrollment_handler(
                        btn,
                        &busy,
                        &err_r,
                        &dlg,
                        &ctx_sub,
                        &apply_vis,
                        "Connect",
                    ));
                }
                (None, None) => {
                    err_r.set_subtitle(NOT_A_CONNECT_LINK);
                    err_r.set_visible(true);
                }
                (Some(note), _) => {
                    let (server, key) = (note.server_address, note.key);
                    busy.set(true);
                    btn.set_sensitive(false);
                    btn.set_label("Connecting…");
                    let btn_c = btn.clone();
                    let busy_c = busy.clone();
                    let err_c = err_r.clone();
                    let dlg_res = dlg.clone();
                    let vis_c = apply_vis.clone();
                    ctx_sub.join_with_recovery(server, key, provider, move |res| {
                        busy_c.set(false);
                        btn_c.set_sensitive(true);
                        btn_c.set_label("Connect");
                        match res {
                            Ok(SyncPersistence::Durable) => {
                                vis_c();
                                dlg_res.add_toast(adw::Toast::new("Connected to sync server"));
                            }
                            Ok(SyncPersistence::SessionOnly(reason)) => {
                                vis_c();
                                dlg_res.add_toast(adw::Toast::new(&format!(
                                    "Connected for this session only — keyring unavailable ({reason})"
                                )));
                            }
                            Err(err) => {
                                err_c.set_subtitle(&err);
                                err_c.set_visible(true);
                            }
                        }
                    });
                }
            }
        });
    }

    {
        let ctx_poll = ctx.clone();
        let refresh_devs = rebuild_devices.clone();
        let refresh_recovery = refresh_recovery.clone();
        let apply_vis = apply_sync_visibility.clone();
        let shown = Rc::new(Cell::new((ctx.has_active_sync(), ctx.account_removed(), ctx.sync_notice())));
        let poll_id = glib::timeout_add_local(Duration::from_millis(SYNC_STATE_POLL_MS), move || {
            let state = (ctx_poll.has_active_sync(), ctx_poll.account_removed(), ctx_poll.sync_notice());
            if shown.replace(state) != state {
                apply_vis();
            }
            if state.0 && !state.1 {
                refresh_devs();
            }
            refresh_recovery();
            glib::ControlFlow::Continue
        });
        let poll_slot = Cell::new(Some(poll_id));
        dialog.connect_closed(move |_| {
            if let Some(id) = poll_slot.take() {
                id.remove();
            }
        });
    }

    apply_sync_visibility();

    {
        let ctx_n = ctx.clone();
        let invite = invite_row.clone();
        notice_btn.connect_clicked(move |_| match ctx_n.sync_notice() {
            Some(SyncNotice::ReconnectRequired | SyncNotice::SetupUnfinished) => {
                invite.grab_focus();
            }
            Some(SyncNotice::SignInRequired | SyncNotice::KeyringUnavailable) | None => {}
        });
    }

    {
        let ctx_a = ctx.clone();
        let vis = apply_sync_visibility.clone();
        let invite = invite_row.clone();
        add_again_row.connect_activated(move |row| {
            row.set_sensitive(false);
            let (row, vis, invite) = (row.clone(), vis.clone(), invite.clone());
            ctx_a.disconnect_sync(move || {
                row.set_sensitive(true);
                vis();
                invite.grab_focus();
            });
        });
    }
    {
        let ctx_o = ctx.clone();
        let dlg_weak = dialog.downgrade();
        let vis = apply_sync_visibility;
        turn_off_row.connect_activated(move |row| {
            let Some(dlg) = dlg_weak.upgrade() else {
                return;
            };
            let alert = adw::AlertDialog::new(Some(TURN_OFF_TITLE), Some(TURN_OFF_BODY));
            alert.add_response("cancel", "Cancel");
            alert.add_response("confirm", "Turn off");
            alert.set_response_appearance("confirm", adw::ResponseAppearance::Destructive);
            alert.set_default_response(Some("cancel"));
            alert.set_close_response("cancel");
            let ctx_c = ctx_o.clone();
            let vis_c = vis.clone();
            let row_c = row.clone();
            alert.connect_response(None, move |_dlg, response| {
                if response == "confirm" {
                    row_c.set_sensitive(false);
                    let (row_done, vis_done) = (row_c.clone(), vis_c.clone());
                    ctx_c.disconnect_sync(move || {
                        row_done.set_sensitive(true);
                        vis_done();
                    });
                }
            });
            alert.present(Some(&dlg));
        });
    }

    page
}

const SYNC_STATE_POLL_MS: u64 = 500;
const MICROSECONDS_PER_SECOND: i64 = 1_000_000;
const DEVICE_REACHABLE_SECONDS: i64 = 24 * 60 * 60;

/// How a device row ends: "Up to date", "Can’t reach it since 4 Dec", or its platform when the server has not seen it.
fn device_status(device: &ListedDevice, now_seconds: i64) -> String {
    if device.is_this_device {
        return "Up to date".to_string();
    }
    if device.last_seen_at <= 0 {
        return platform_label(&device.platform).to_string();
    }
    if now_seconds - device.last_seen_at <= DEVICE_REACHABLE_SECONDS {
        return "Up to date".to_string();
    }
    let day = glib::DateTime::from_unix_local(device.last_seen_at)
        .ok()
        .and_then(|date| date.format("%-d %b").ok())
        .map(|text| text.to_string())
        .unwrap_or_default();
    format!("Can’t reach it since {day}")
}

fn platform_label(raw: &str) -> &str {
    match raw {
        "macOS" => "Mac",
        "iOS" => "iPhone",
        "windows" => "Windows",
        "android" => "Android",
        "linux" => "Linux",
        "web" => "Browser",
        other => other,
    }
}

/// What the Devices page shows of the account's inbox tokens: the "Send to Yank by email" switch, and below it the
/// tokens the switch did not make, each with a way to revoke it. Nothing shows for tokens when there are none.
#[derive(Clone)]
struct TokenRows {
    email_group: adw::PreferencesGroup,
    switch: adw::SwitchRow,
    browser_switch: adw::SwitchRow,
    others: adw::PreferencesGroup,
    rows: Rc<RefCell<Vec<adw::ActionRow>>>,
    /// Set while the switch is moved by code, so that it does not count as a choice.
    quiet: Rc<Cell<bool>>,
}

impl TokenRows {
    fn set_switch(&self, on: bool) {
        self.quiet.set(true);
        self.switch.set_active(on);
        self.quiet.set(false);
    }

    fn set_browser_switch(&self, on: bool) {
        self.quiet.set(true);
        self.browser_switch.set_active(on);
        self.quiet.set(false);
    }
}

/// Builds the token rows on the page. Returns what reads the tokens again.
fn build_tokens_group(ctx: &AppContext, dialog: &adw::Dialog, page: &adw::PreferencesPage) -> Rc<dyn Fn()> {
    let switch = adw::SwitchRow::builder().title(EMAIL_SWITCH_TITLE).build();
    let email_group = adw::PreferencesGroup::builder().visible(false).build();
    email_group.add(&switch);
    let browser_switch = adw::SwitchRow::builder().title(BROWSER_SWITCH_TITLE).build();
    email_group.add(&browser_switch);
    page.add(&email_group);
    let others = adw::PreferencesGroup::builder().title("Other tokens").visible(false).build();
    page.add(&others);
    let ui = TokenRows {
        email_group,
        switch: switch.clone(),
        browser_switch: browser_switch.clone(),
        others,
        rows: Rc::new(RefCell::new(Vec::new())),
        quiet: Rc::new(Cell::new(false)),
    };

    {
        let ctx = ctx.clone();
        let dialog = dialog.downgrade();
        let ui = ui.clone();
        switch.connect_active_notify(move |row| {
            let Some(dialog) = dialog.upgrade() else {
                return;
            };
            if ui.quiet.get() {
                return;
            }
            let on = row.is_active();
            if on {
                row.set_sensitive(false);
                let ctx_done = ctx.clone();
                let dialog_done = dialog.clone();
                let ui_done = ui.clone();
                ctx.turn_on_email(move |res| {
                    match res {
                        Some(keys) => show_email_keys_sheet(&dialog_done, &ctx_done, &keys),
                        None => {
                            ui_done.set_switch(false);
                            dialog_done.add_toast(adw::Toast::new(EMAIL_ON_FAILED));
                        }
                    }
                    read_inbox_tokens(&ctx_done, &dialog_done, &ui_done);
                });
            } else {
                confirm_email_off(&dialog, &ctx, &ui);
            }
        });
    }

    {
        let ctx = ctx.clone();
        let dialog = dialog.downgrade();
        let ui = ui.clone();
        browser_switch.connect_active_notify(move |row| {
            let Some(dialog) = dialog.upgrade() else {
                return;
            };
            if ui.quiet.get() {
                return;
            }
            if row.is_active() {
                row.set_sensitive(false);
                let ctx_done = ctx.clone();
                let dialog_done = dialog.clone();
                let ui_done = ui.clone();
                ctx.turn_on_browser_save(move |res| {
                    match res {
                        Some(send_key) => show_browser_key_sheet(&dialog_done, &ctx_done, &send_key),
                        None => {
                            ui_done.set_browser_switch(false);
                            dialog_done.add_toast(adw::Toast::new(EMAIL_ON_FAILED));
                        }
                    }
                    read_inbox_tokens(&ctx_done, &dialog_done, &ui_done);
                });
            } else {
                confirm_browser_off(&dialog, &ctx, &ui);
            }
        });
    }

    let ctx = ctx.clone();
    let dialog = dialog.downgrade();
    Rc::new(move || {
        if let Some(dialog) = dialog.upgrade() {
            read_inbox_tokens(&ctx, &dialog, &ui);
        }
    })
}

fn confirm_browser_off(dialog: &adw::Dialog, ctx: &AppContext, ui: &TokenRows) {
    let alert = adw::AlertDialog::new(Some(BROWSER_OFF_TITLE), Some(BROWSER_OFF_BODY));
    alert.add_response("cancel", "Cancel");
    alert.add_response("off", "Turn off");
    alert.set_response_appearance("off", adw::ResponseAppearance::Destructive);
    alert.set_default_response(Some("cancel"));
    alert.set_close_response("cancel");
    let ctx_c = ctx.clone();
    let dialog_c = dialog.clone();
    let ui_c = ui.clone();
    alert.connect_response(None, move |_dlg, response| {
        if response != "off" {
            ui_c.set_browser_switch(true);
            return;
        }
        ui_c.browser_switch.set_sensitive(false);
        let ctx_done = ctx_c.clone();
        let dialog_done = dialog_c.clone();
        let ui_done = ui_c.clone();
        ctx_c.turn_off_browser_save(move |turned_off| {
            if !turned_off {
                dialog_done.add_toast(adw::Toast::new(EMAIL_OFF_FAILED));
            }
            read_inbox_tokens(&ctx_done, &dialog_done, &ui_done);
        });
    });
    alert.present(Some(dialog));
}

fn confirm_email_off(dialog: &adw::Dialog, ctx: &AppContext, ui: &TokenRows) {
    let alert = adw::AlertDialog::new(Some(EMAIL_OFF_TITLE), Some(EMAIL_OFF_BODY));
    alert.add_response("cancel", "Cancel");
    alert.add_response("off", "Turn off");
    alert.set_response_appearance("off", adw::ResponseAppearance::Destructive);
    alert.set_default_response(Some("cancel"));
    alert.set_close_response("cancel");
    let ctx_c = ctx.clone();
    let dialog_c = dialog.clone();
    let ui_c = ui.clone();
    alert.connect_response(None, move |_dlg, response| {
        if response != "off" {
            ui_c.set_switch(true);
            return;
        }
        ui_c.switch.set_sensitive(false);
        let ctx_done = ctx_c.clone();
        let dialog_done = dialog_c.clone();
        let ui_done = ui_c.clone();
        ctx_c.turn_off_email(move |turned_off| {
            if !turned_off {
                dialog_done.add_toast(adw::Toast::new(EMAIL_OFF_FAILED));
            }
            read_inbox_tokens(&ctx_done, &dialog_done, &ui_done);
        });
    });
    alert.present(Some(dialog));
}

fn read_inbox_tokens(ctx: &AppContext, dialog: &adw::Dialog, ui: &TokenRows) {
    if !ctx.has_active_sync() || ctx.account_removed() {
        ui.email_group.set_visible(false);
        ui.others.set_visible(false);
        return;
    }
    let ctx_rows = ctx.clone();
    let dialog = dialog.clone();
    let ui = ui.clone();
    ctx.list_inbox_tokens(move |tokens| {
        ui.switch.set_sensitive(true);
        ui.browser_switch.set_sensitive(true);
        let Some(tokens) = tokens else {
            return;
        };
        ui.email_group.set_visible(true);
        ui.set_switch(tokens.iter().any(InboxToken::is_email_switch_token));
        ui.set_browser_switch(tokens.iter().any(InboxToken::is_browser_save_token));
        for row in ui.rows.borrow_mut().drain(..) {
            ui.others.remove(&row);
        }
        let others: Vec<InboxToken> = tokens.into_iter().filter(InboxToken::is_other).collect();
        ui.others.set_visible(!others.is_empty());
        for token in others {
            let row = adw::ActionRow::builder().title(&token.name).use_markup(false).build();
            let revoke = gtk4::Button::with_label("Revoke");
            revoke.set_valign(gtk4::Align::Center);
            revoke.update_property(&[gtk4::accessible::Property::Label(&format!("Revoke {}", token.name))]);
            row.add_suffix(&revoke);
            ui.others.add(&row);
            ui.rows.borrow_mut().push(row);
            let ctx_revoke = ctx_rows.clone();
            let dialog_revoke = dialog.downgrade();
            let ui_revoke = ui.clone();
            revoke.connect_clicked(move |_| {
                let Some(dialog_read) = dialog_revoke.upgrade() else {
                    return;
                };
                let ctx_read = ctx_revoke.clone();
                let ui_read = ui_revoke.clone();
                let name = token.name.clone();
                ctx_revoke.revoke_token(token.id.clone(), move |revoked| {
                    if !revoked {
                        dialog_read.add_toast(adw::Toast::new(&format!("Could not revoke {name}. Try again.")));
                    }
                    read_inbox_tokens(&ctx_read, &dialog_read, &ui_read);
                });
            });
        }
    });
}

/// Shows the keys of the email switch once. They are kept nowhere on this computer.
fn show_email_keys_sheet(parent: &adw::Dialog, ctx: &AppContext, keys: &EmailKeys) {
    let sheet = adw::Dialog::builder()
        .title(EMAIL_SWITCH_TITLE)
        .content_width(480)
        .build();
    let bx = gtk4::Box::new(gtk4::Orientation::Vertical, 16);
    bx.set_margin_top(20);
    bx.set_margin_bottom(20);
    bx.set_margin_start(24);
    bx.set_margin_end(24);

    let note = gtk4::Label::new(Some("Shown once. Save these before closing."));
    note.add_css_class("yank-row-secondary");
    note.set_xalign(0.0);
    bx.append(&note);
    bx.append(&copy_field(ctx, "Email intake URL (POST message/rfc822)", &keys.address));
    bx.append(&copy_field(ctx, "Email bearer token (YANK_EMAIL_TOKEN)", &keys.email_token));
    bx.append(&copy_field(ctx, "Webhook send key (YANK_SEND_KEY)", &keys.send_key));

    let done = gtk4::Button::with_label("Done");
    done.add_css_class("suggested-action");
    done.add_css_class("yank-primary-btn");
    done.set_halign(gtk4::Align::End);
    {
        let sheet = sheet.clone();
        done.connect_clicked(move |_| {
            sheet.close();
        });
    }
    bx.append(&done);

    let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    wrapper.append(&adw::HeaderBar::new());
    wrapper.append(&bx);
    sheet.set_child(Some(&wrapper));
    sheet.present(Some(parent));
}

/// Shows the send key of "Save from the browser" once. It is kept nowhere on this computer.
fn show_browser_key_sheet(parent: &adw::Dialog, ctx: &AppContext, send_key: &str) {
    let sheet = adw::Dialog::builder().title(BROWSER_SWITCH_TITLE).content_width(480).build();
    let bx = gtk4::Box::new(gtk4::Orientation::Vertical, 16);
    bx.set_margin_top(20);
    bx.set_margin_bottom(20);
    bx.set_margin_start(24);
    bx.set_margin_end(24);

    let note = gtk4::Label::new(Some("Shown once. Paste it into the extension's options."));
    note.add_css_class("yank-row-secondary");
    note.set_xalign(0.0);
    bx.append(&note);
    bx.append(&copy_field(ctx, "Send key for the browser extension", send_key));

    let done = gtk4::Button::with_label("Done");
    done.add_css_class("suggested-action");
    done.add_css_class("yank-primary-btn");
    done.set_halign(gtk4::Align::End);
    {
        let sheet = sheet.clone();
        done.connect_clicked(move |_| {
            sheet.close();
        });
    }
    bx.append(&done);

    let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    wrapper.append(&adw::HeaderBar::new());
    wrapper.append(&bx);
    sheet.set_child(Some(&wrapper));
    sheet.present(Some(parent));
}

/// One value on its own line with a button that copies it without leaving it in the clipboard history.
fn copy_field(ctx: &AppContext, label: &str, value: &str) -> gtk4::Box {
    let field = gtk4::Box::new(gtk4::Orientation::Vertical, 4);
    let caption = gtk4::Label::new(Some(label));
    caption.add_css_class("yank-row-secondary");
    caption.set_xalign(0.0);
    field.append(&caption);

    let line = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
    let entry = gtk4::Entry::builder().text(value).editable(false).hexpand(true).build();
    entry.add_css_class("yank-code-mono");
    entry.update_property(&[gtk4::accessible::Property::Label(label)]);
    line.append(&entry);
    let copy = gtk4::Button::with_label("Copy");
    copy.update_property(&[gtk4::accessible::Property::Label(&format!("Copy {label}"))]);
    {
        let ctx = ctx.clone();
        let value = value.to_string();
        copy.connect_clicked(move |btn| {
            if ctx.clipboard.copy_sensitive_text(&value) {
                btn.set_label("Copied");
                let btn_reset = btn.clone();
                glib::timeout_add_local_once(Duration::from_secs(2), move || {
                    btn_reset.set_label("Copy");
                });
            } else {
                btn.set_label("Could not copy");
            }
        });
    }
    line.append(&copy);
    field.append(&line);
    field
}

/// The "Recovery key" row of the Devices page: when it was saved, and a way to make a new one.
/// Returns what refreshes it from the last device list.
fn build_recovery_group(ctx: &AppContext, dialog: &adw::Dialog, page: &adw::PreferencesPage) -> Rc<dyn Fn()> {
    let group = adw::PreferencesGroup::new();
    let row = adw::ActionRow::builder().title("Recovery key").use_markup(false).build();
    let button = gtk4::Button::new();
    button.set_valign(gtk4::Align::Center);
    row.add_suffix(&button);
    group.add(&row);
    page.add(&group);

    let busy = Rc::new(Cell::new(false));
    let refresh: Rc<dyn Fn()> = {
        let ctx = ctx.clone();
        let group = group.clone();
        let row = row.clone();
        let button = button.clone();
        let busy = busy.clone();
        Rc::new(move || {
            let summary = ctx.recovery_summary();
            group.set_visible(ctx.has_active_sync() && !ctx.account_removed() && summary.available);
            row.set_subtitle(&recovery_status(&summary));
            button.set_label(if summary.has_own { "Make a new one…" } else { "Set up a separate one…" });
            button.set_sensitive(!busy.get());
        })
    };
    {
        let ctx = ctx.clone();
        let dialog = dialog.downgrade();
        let refresh = refresh.clone();
        button.connect_clicked(move |_| {
            let Some(dialog) = dialog.upgrade() else {
                return;
            };
            let replace = ctx.recovery_summary().has_own;
            let (title, body, action, appearance) = if replace {
                (NEW_KEY_TITLE, NEW_KEY_BODY, NEW_KEY_ACTION, adw::ResponseAppearance::Destructive)
            } else {
                (SEPARATE_KEY_TITLE, SEPARATE_KEY_BODY, SEPARATE_KEY_ACTION, adw::ResponseAppearance::Suggested)
            };
            let alert = adw::AlertDialog::new(Some(title), Some(body));
            alert.add_response("cancel", "Cancel");
            alert.add_response("confirm", action);
            alert.set_response_appearance("confirm", appearance);
            alert.set_default_response(Some("cancel"));
            alert.set_close_response("cancel");
            let ctx = ctx.clone();
            let parent = dialog.clone();
            let busy = busy.clone();
            let refresh = refresh.clone();
            alert.connect_response(None, move |_, response| {
                if response == "confirm" {
                    make_recovery_key(&ctx, &parent, &busy, &refresh, replace);
                }
            });
            alert.present(Some(&dialog));
        });
    }
    refresh();
    refresh
}

fn recovery_status(summary: &RecoverySummary) -> String {
    if summary.unsaved {
        return "Not saved yet".to_string();
    }
    if !summary.has_own {
        return "Not saved yet".to_string();
    }
    match summary.set_at.and_then(|seconds| glib::DateTime::from_unix_local(seconds).ok()) {
        Some(date) => format!("Saved {}", date.format("%-d %b").map(|text| text.to_string()).unwrap_or_default()),
        None => "Saved".to_string(),
    }
}

fn make_recovery_key(
    ctx: &AppContext,
    dialog: &adw::Dialog,
    busy: &Rc<Cell<bool>>,
    refresh: &Rc<dyn Fn()>,
    replace: bool,
) {
    busy.set(true);
    refresh();
    let ctx_done = ctx.clone();
    let dialog_done = dialog.clone();
    let busy_done = busy.clone();
    let refresh_done = refresh.clone();
    ctx.make_recovery_key(replace, move |made| {
        busy_done.set(false);
        match made {
            Ok(recovery_key) => show_recovery_key_sheet(&dialog_done, &ctx_done, &recovery_key),
            Err(err) => dialog_done.add_toast(adw::Toast::new(&err)),
        }
        refresh_done();
    });
}

fn show_recovery_key_sheet(
    parent: &adw::Dialog,
    ctx: &AppContext,
    recovery_key: &str,
) {
    ctx.note_unsaved_recovery_key(recovery_key);
    let sheet = adw::Dialog::builder()
        .title("Save your recovery key")
        .content_width(480)
        .can_close(false)
        .build();

    let bx = gtk4::Box::new(gtk4::Orientation::Vertical, 16);
    bx.set_margin_top(20);
    bx.set_margin_bottom(20);
    bx.set_margin_start(24);
    bx.set_margin_end(24);

    let header = adw::HeaderBar::new();
    header.set_show_end_title_buttons(false);
    header.set_show_start_title_buttons(false);

    let grouped = format_grouped_code(recovery_key, 5);
    let frame = gtk4::Frame::new(None);
    let key_lbl = gtk4::Label::new(Some(&grouped));
    key_lbl.add_css_class("yank-code-mono");
    key_lbl.set_selectable(false);
    key_lbl.set_wrap(true);
    key_lbl.set_justify(gtk4::Justification::Center);
    key_lbl.set_margin_top(16);
    key_lbl.set_margin_bottom(16);
    key_lbl.set_margin_start(16);
    key_lbl.set_margin_end(16);
    frame.set_child(Some(&key_lbl));
    bx.append(&frame);

    let note = gtk4::Label::new(Some(
        "It is the only way back if you lose every device. Yank shows it once.",
    ));
    note.add_css_class("yank-row-secondary");
    note.set_wrap(true);
    note.set_xalign(0.0);
    bx.append(&note);

    let copy_err = gtk4::Label::new(None);
    copy_err.add_css_class("yank-inline-error");
    copy_err.set_xalign(0.0);
    copy_err.set_visible(false);
    bx.append(&copy_err);

    let actions = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
    actions.set_valign(gtk4::Align::Start);
    let copy_btn = gtk4::Button::with_label("Copy");
    copy_btn.set_valign(gtk4::Align::Start);
    let copy_recovery_action: Rc<dyn Fn()> = {
        let ctx_c = ctx.clone();
        let note = recovery_note(&ctx.settings.borrow().sync_server_address, recovery_key);
        let err_l = copy_err;
        let btn_c = copy_btn.clone();
        Rc::new(move || {
            if ctx_c.clipboard.copy_sensitive_text(&note) {
                err_l.set_visible(false);
                btn_c.set_label("Copied");
                let btn_reset = btn_c.clone();
                glib::timeout_add_local_once(Duration::from_secs(2), move || {
                    btn_reset.set_label("Copy");
                });
            } else {
                err_l.set_text("Could not copy recovery key");
                err_l.set_visible(true);
            }
        })
    };
    {
        let copy_cb = copy_recovery_action.clone();
        copy_btn.connect_clicked(move |_| copy_cb());
    }
    {
        let key_ctrl = gtk4::EventControllerKey::new();
        let copy_cb = copy_recovery_action;
        key_ctrl.connect_key_pressed(move |_, key, _, state| {
            if state.contains(gdk::ModifierType::CONTROL_MASK)
                && matches!(key, gdk::Key::c | gdk::Key::C)
            {
                copy_cb();
                return glib::Propagation::Stop;
            }
            glib::Propagation::Proceed
        });
        sheet.add_controller(key_ctrl);
    }
    actions.append(&copy_btn);

    let spacer = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
    spacer.set_hexpand(true);
    actions.append(&spacer);

    let hold_btn = hold_confirm_button(
        "Hold: I saved it",
        Rc::new({
            let sheet_c = sheet.clone();
            let ctx_c = ctx.clone();
            move || {
                ctx_c.recovery_key_saved();
                sheet_c.set_can_close(true);
                sheet_c.close();
            }
        }),
    );
    actions.append(&hold_btn);
    bx.append(&actions);

    let footnote = gtk4::Label::new(Some("Copying keeps it out of your history."));
    footnote.add_css_class("yank-row-secondary");
    footnote.set_xalign(0.0);
    bx.append(&footnote);

    let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    wrapper.append(&header);
    wrapper.append(&bx);
    sheet.set_child(Some(&wrapper));
    sheet.present(Some(parent));
}

/// The names of devices as part of a sentence: "A", "A and B", "A, B and C".
fn join_names(names: &[String]) -> String {
    match names.split_last() {
        None => String::new(),
        Some((last, [])) => last.clone(),
        Some((last, rest)) => format!("{} and {last}", rest.join(", ")),
    }
}

/// What the person is told about the devices that cannot take the new account key.
fn pair_again_line(names: &[String]) -> String {
    format!("{} will need to pair again.", join_names(names))
}

/// Asks whether to remove a device. Removing changes the account key, so it says what that means first.
fn confirm_device_removal(dialog: &adw::Dialog, ctx: &AppContext, device: &ListedDevice) {
    let preview = ctx.removal_preview(&device.id);
    let mut body = REMOVE_DEVICE_BODY.to_string();
    if !preview.must_pair_again.is_empty() {
        body.push_str(&format!(" {}", pair_again_line(&preview.must_pair_again)));
    }
    let alert = adw::AlertDialog::new(Some(&format!("Remove {}?", device.name)), Some(&body));
    alert.add_response("cancel", "Cancel");
    alert.add_response("remove", "Remove");
    alert.set_response_appearance("remove", adw::ResponseAppearance::Destructive);
    alert.set_default_response(Some("cancel"));
    alert.set_close_response("cancel");
    let ctx_c = ctx.clone();
    let dialog_c = dialog.clone();
    let id = device.id.clone();
    let name = device.name.clone();
    alert.connect_response(None, move |_dlg, response| {
        if response != "remove" {
            return;
        }
        let ctx_done = ctx_c.clone();
        let dialog_done = dialog_c.clone();
        let removed = name.clone();
        ctx_c.remove_device(id.clone(), move |notice| {
            let failed = notice.result.is_err();
            match notice.result {
                Ok(pair_again) => {
                    let mut notice = format!("{removed} removed.");
                    if !pair_again.is_empty() {
                        notice.push_str(&format!(" {}", pair_again_line(&pair_again)));
                    }
                    dialog_done.add_toast(adw::Toast::new(&notice));
                }
                Err(err) => dialog_done.add_toast(adw::Toast::new(&format!("Could not remove {removed}: {err}"))),
            }
            if let Some(recovery_key) = notice.recovery_key {
                if failed {
                    dialog_done.add_toast(adw::Toast::new(RECOVERY_KEY_KEPT));
                }
                show_recovery_key_sheet(&dialog_done, &ctx_done, &recovery_key);
            }
        });
    });
    alert.present(Some(dialog));
}

/// What happens when an account was made, from a token or from an invite link: the recovery key is shown once.
fn enrollment_handler(
    btn: &gtk4::Button,
    busy: &Rc<Cell<bool>>,
    error_row: &adw::ActionRow,
    dialog: &adw::Dialog,
    ctx: &AppContext,
    apply_visibility: &Rc<dyn Fn()>,
    idle_label: &'static str,
) -> impl FnOnce(Result<(String, SyncPersistence), String>) + 'static + use<> {
    let btn = btn.clone();
    let busy = busy.clone();
    let error_row = error_row.clone();
    let dialog = dialog.clone();
    let ctx = ctx.clone();
    let apply_visibility = apply_visibility.clone();
    move |res| {
        busy.set(false);
        btn.set_sensitive(true);
        btn.set_label(idle_label);
        match res {
            Ok((recovery_key, persistence)) => {
                apply_visibility();
                if let SyncPersistence::SessionOnly(reason) = persistence {
                    dialog.add_toast(adw::Toast::new(&format!(
                        "Session-only connection — keyring unavailable ({reason})"
                    )));
                }
                show_recovery_key_sheet(&dialog, &ctx, &recovery_key);
            }
            Err(err) => {
                error_row.set_subtitle(&err);
                error_row.set_visible(true);
            }
        }
    }
}

/// Shows what a device joining with a code is waiting for, with the time that is left.
fn show_join_step(
    row: &adw::ActionRow,
    copy_btn: &gtk4::Button,
    copy_slot: &RefCell<String>,
    timer_slot: &Rc<RefCell<Option<glib::SourceId>>>,
    step: JoinStep,
) {
    let (title, lead, copyable, expires) = match step {
        JoinStep::Type { code, expires } => (JOIN_TYPE_TITLE, code.clone(), code, expires),
        JoinStep::Waiting { expires } => (WAITING_FOR_DEVICE, String::new(), String::new(), expires),
        JoinStep::Compare { digits, expires } => (
            JOIN_COMPARE_TITLE,
            format_check_digits(&digits),
            String::new(),
            expires,
        ),
    };
    row.set_title(title);
    copy_btn.set_visible(!copyable.is_empty());
    *copy_slot.borrow_mut() = copyable;
    row.set_visible(true);
    let (_, countdown) = format_countdown(expires, now_unix_seconds());
    row.set_subtitle(&join_subtitle(&lead, Some(&countdown)));
    if let Some(prev) = timer_slot.borrow_mut().take() {
        prev.remove();
    }
    let row_weak = row.downgrade();
    let timer_tick = timer_slot.clone();
    let src = glib::timeout_add_local(Duration::from_secs(1), move || {
        let Some(row) = row_weak.upgrade() else {
            let _ = timer_tick.borrow_mut().take();
            return glib::ControlFlow::Break;
        };
        let (remaining, countdown) = format_countdown(expires, now_unix_seconds());
        if remaining == 0 {
            let _ = timer_tick.borrow_mut().take();
            row.set_subtitle(&join_subtitle(&lead, None));
            glib::ControlFlow::Break
        } else {
            row.set_subtitle(&join_subtitle(&lead, Some(&countdown)));
            glib::ControlFlow::Continue
        }
    });
    *timer_slot.borrow_mut() = Some(src);
}

fn join_subtitle(lead: &str, countdown: Option<&str>) -> String {
    let rest = match countdown {
        Some(left) => format!("expires in {left}"),
        None => "expired".to_string(),
    };
    if lead.is_empty() {
        rest
    } else {
        format!("{lead} · {rest}")
    }
}

/// The six digits that both devices show, in two groups of three.
fn format_check_digits(digits: &str) -> String {
    let characters: Vec<char> = digits.chars().collect();
    let (first, second) = characters.split_at(characters.len().div_ceil(2));
    format!(
        "{} {}",
        first.iter().collect::<String>(),
        second.iter().collect::<String>()
    )
}

/// The parts of the add-device sheet that change while a code is offered and a device is picked.
#[derive(Clone)]
struct AddDeviceWidgets {
    instruction: gtk4::Label,
    qr_slot: gtk4::Box,
    code_row: gtk4::Box,
    code_label: gtk4::Label,
    copy_link: gtk4::Button,
    link_entry: gtk4::Entry,
    candidates: gtk4::ListBox,
    expiry: gtk4::Label,
    confirm_entry: gtk4::Entry,
    approve: gtk4::Button,
    new_code: gtk4::Button,
    stack: gtk4::Stack,
    check_title: gtk4::Label,
    check_digits: gtk4::Label,
    add_picked: gtk4::Button,
    state: gtk4::Label,
}

/// What the sheet knows about the devices that answered the code and the one the person picked.
#[derive(Default)]
struct HelloState {
    shown: RefCell<Vec<PairingHello>>,
    picked: RefCell<Option<PairingHello>>,
    poll_in_flight: Cell<bool>,
    pick_in_flight: Cell<bool>,
    poll_error_shown: Cell<bool>,
}

fn show_add_device_sheet(
    parent: &adw::Dialog,
    ctx: &AppContext,
    initial_offer: PairingOffer,
    on_paired: Rc<dyn Fn()>,
) {
    let sheet = adw::Dialog::builder()
        .title("Add device")
        .content_width(400)
        .build();

    let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    let header = adw::HeaderBar::new();
    wrapper.append(&header);

    let bx = gtk4::Box::new(gtk4::Orientation::Vertical, 12);
    bx.set_margin_top(16);
    bx.set_margin_bottom(20);
    bx.set_margin_start(24);
    bx.set_margin_end(24);

    let current_offer = Rc::new(RefCell::new(initial_offer));
    let abort_slot: Rc<RefCell<Option<tokio::task::AbortHandle>>> = Rc::new(RefCell::new(None));
    let timer_slot: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
    let poll_slot: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
    let hellos = Rc::new(HelloState::default());

    let setup = gtk4::Box::new(gtk4::Orientation::Vertical, 12);

    let instruction = gtk4::Label::new(None);
    instruction.set_wrap(true);
    instruction.set_xalign(0.0);
    setup.append(&instruction);

    let qr_slot = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    qr_slot.set_halign(gtk4::Align::Center);
    setup.append(&qr_slot);

    let code_row = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
    code_row.set_halign(gtk4::Align::Center);
    let code_lbl = gtk4::Label::new(None);
    code_lbl.add_css_class("yank-code-mono");
    code_lbl.set_selectable(false);
    let copy_code_btn = gtk4::Button::with_label("Copy");
    copy_code_btn.set_valign(gtk4::Align::Center);
    {
        let ctx_cp = ctx.clone();
        let offer_ref = current_offer.clone();
        let parent_t = parent.downgrade();
        copy_code_btn.connect_clicked(move |btn| {
            let code = offer_ref.borrow().pairing_code.clone();
            if ctx_cp.clipboard.copy_sensitive_text(&code) {
                btn.set_label("Copied");
                let btn_reset = btn.clone();
                glib::timeout_add_local_once(Duration::from_secs(2), move || {
                    btn_reset.set_label("Copy");
                });
            } else if let Some(parent) = parent_t.upgrade() {
                parent.add_toast(adw::Toast::new("Could not copy pairing code"));
            }
        });
    }
    code_row.append(&code_lbl);
    code_row.append(&copy_code_btn);
    setup.append(&code_row);

    let copy_link_btn = gtk4::Button::with_label("Copy link");
    copy_link_btn.set_halign(gtk4::Align::Center);
    {
        let ctx_cp = ctx.clone();
        let offer_ref = current_offer.clone();
        let parent_t = parent.downgrade();
        copy_link_btn.connect_clicked(move |btn| {
            let link = {
                let offer = offer_ref.borrow();
                pairing_link(&offer.server_address, &offer.compact_pairing_code())
            };
            if ctx_cp.clipboard.copy_sensitive_text(&link) {
                btn.set_label("Copied");
                let btn_reset = btn.clone();
                glib::timeout_add_local_once(Duration::from_secs(2), move || {
                    btn_reset.set_label("Copy link");
                });
            } else if let Some(parent) = parent_t.upgrade() {
                parent.add_toast(adw::Toast::new("Could not copy link"));
            }
        });
    }
    setup.append(&copy_link_btn);

    let link_entry = gtk4::Entry::builder()
        .placeholder_text(PASTE_LINK_PLACEHOLDER)
        .build();
    link_entry.update_property(&[gtk4::accessible::Property::Label(PASTE_LINK_LABEL)]);
    setup.append(&link_entry);

    let candidates = gtk4::ListBox::new();
    candidates.add_css_class("boxed-list");
    candidates.set_selection_mode(gtk4::SelectionMode::None);
    candidates.update_property(&[gtk4::accessible::Property::Label("Devices that answered")]);
    candidates.set_visible(false);
    setup.append(&candidates);

    let expiry_lbl = gtk4::Label::new(None);
    expiry_lbl.add_css_class("yank-row-secondary");
    expiry_lbl.set_halign(gtk4::Align::Center);
    setup.append(&expiry_lbl);

    let confirm_entry = gtk4::Entry::builder()
        .placeholder_text("Number on the other device")
        .build();
    setup.append(&confirm_entry);

    let approve_btn = gtk4::Button::with_label("Add device");
    approve_btn.add_css_class("suggested-action");
    approve_btn.add_css_class("yank-primary-btn");
    setup.append(&approve_btn);

    let new_code_btn = gtk4::Button::with_label("New code");
    new_code_btn.set_visible(false);
    setup.append(&new_code_btn);

    let cancel_btn = gtk4::Button::with_label("Cancel");
    {
        let sheet_c = sheet.downgrade();
        cancel_btn.connect_clicked(move |_| {
            if let Some(sheet) = sheet_c.upgrade() {
                sheet.close();
            }
        });
    }
    setup.append(&cancel_btn);

    let check = gtk4::Box::new(gtk4::Orientation::Vertical, 12);
    let check_title = gtk4::Label::new(None);
    check_title.add_css_class("title-2");
    check_title.set_wrap(true);
    check_title.set_xalign(0.0);
    check.append(&check_title);
    let check_body = gtk4::Label::new(Some("Check that it shows the same number."));
    check_body.set_wrap(true);
    check_body.set_xalign(0.0);
    check.append(&check_body);
    let check_digits = gtk4::Label::new(None);
    check_digits.add_css_class("title-1");
    check_digits.add_css_class("yank-code-mono");
    check_digits.set_selectable(false);
    check_digits.set_halign(gtk4::Align::Center);
    check.append(&check_digits);
    let check_actions = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
    check_actions.set_homogeneous(true);
    let dont_add_btn = gtk4::Button::with_label("Don’t add");
    {
        let sheet_c = sheet.downgrade();
        dont_add_btn.connect_clicked(move |_| {
            if let Some(sheet) = sheet_c.upgrade() {
                sheet.close();
            }
        });
    }
    let add_picked_btn = gtk4::Button::with_label("Add device");
    add_picked_btn.add_css_class("suggested-action");
    add_picked_btn.add_css_class("yank-primary-btn");
    check_actions.append(&dont_add_btn);
    check_actions.append(&add_picked_btn);
    check.append(&check_actions);

    let stack = gtk4::Stack::new();
    stack.add_named(&setup, Some(ADD_DEVICE_SETUP_PAGE));
    stack.add_named(&check, Some(ADD_DEVICE_CHECK_PAGE));
    bx.append(&stack);

    let state_lbl = gtk4::Label::new(None);
    state_lbl.add_css_class("yank-row-secondary");
    state_lbl.set_wrap(true);
    state_lbl.set_halign(gtk4::Align::Center);
    state_lbl.set_visible(false);
    bx.append(&state_lbl);

    let widgets = AddDeviceWidgets {
        instruction,
        qr_slot,
        code_row,
        code_label: code_lbl,
        copy_link: copy_link_btn,
        link_entry,
        candidates,
        expiry: expiry_lbl,
        confirm_entry,
        approve: approve_btn,
        new_code: new_code_btn,
        stack,
        check_title,
        check_digits,
        add_picked: add_picked_btn,
        state: state_lbl,
    };

    let pick: Rc<dyn Fn(PairingHello)> = {
        let ctx_k = ctx.clone();
        let offer_k = current_offer.clone();
        let w_k = widgets.clone();
        let state_k = hellos.clone();
        Rc::new(move |hello: PairingHello| {
            if state_k.pick_in_flight.replace(true) {
                return;
            }
            w_k.candidates.set_sensitive(false);
            let offer = offer_k.borrow().clone();
            let w_done = w_k.clone();
            let state_done = state_k.clone();
            let chosen = hello.clone();
            ctx_k.show_pairing_check(offer, hello, move |res| match res {
                Ok(digits) => {
                    w_done
                        .check_title
                        .set_text(&format!("Add “{}”?", chosen.name));
                    w_done.check_digits.set_text(&format_check_digits(&digits));
                    w_done.state.set_visible(false);
                    *state_done.picked.borrow_mut() = Some(chosen);
                    w_done.stack.set_visible_child_name(ADD_DEVICE_CHECK_PAGE);
                }
                Err(err) => {
                    state_done.pick_in_flight.set(false);
                    w_done.candidates.set_sensitive(true);
                    w_done.state.set_text(&err);
                    w_done.state.set_visible(true);
                }
            });
        })
    };

    let poll_hellos: Rc<dyn Fn()> = {
        let ctx_p = ctx.clone();
        let offer_ref = current_offer.clone();
        let w = widgets.clone();
        let state = hellos.clone();
        Rc::new(move || {
            if state.pick_in_flight.get() || state.poll_in_flight.replace(true) {
                return;
            }
            let offer = offer_ref.borrow().clone();
            let w_done = w.clone();
            let state_done = state.clone();
            let pick_done = pick.clone();
            ctx_p.poll_pairing_hellos(offer, move |res| {
                state_done.poll_in_flight.set(false);
                if state_done.pick_in_flight.get() {
                    return;
                }
                match res {
                    Ok(found) => {
                        if state_done.poll_error_shown.replace(false) {
                            w_done.state.set_visible(false);
                        }
                        show_candidates(&w_done.candidates, &state_done, found, &pick_done);
                    }
                    Err(err) => {
                        state_done.poll_error_shown.set(true);
                        w_done.state.set_text(&err);
                        w_done.state.set_visible(true);
                    }
                }
            });
        })
    };

    let load_offer: Rc<dyn Fn(PairingOffer)> = {
        let offer_slot = current_offer.clone();
        let w = widgets.clone();
        let timers = timer_slot.clone();
        let polls = poll_slot.clone();
        let state = hellos.clone();
        let poll_once = poll_hellos.clone();
        Rc::new(move |offer: PairingOffer| {
            let pairing2 = offer.is_pairing2();
            let scanned = offer.is_scanned();
            let qr_payload = if pairing2 {
                pairing_link(&offer.server_address, &offer.compact_pairing_code())
            } else {
                format!(
                    "yank-pair:{}#{}",
                    offer.server_address,
                    offer.compact_pairing_code()
                )
            };
            let expires = offer.expires;
            while let Some(child) = w.qr_slot.first_child() {
                w.qr_slot.remove(&child);
            }
            if !scanned {
                w.qr_slot.append(&qr_code_widget(&qr_payload, ADD_DEVICE_QR_SIZE));
            }
            w.qr_slot.set_visible(!scanned);
            w.instruction.set_text(if scanned {
                SCANNED_INSTRUCTION
            } else if pairing2 {
                "Scan it with Yank on the other device, or open the link there."
            } else {
                "Scan it with Yank on the other device, or enter the code there."
            });
            w.code_label.set_text(&offer.pairing_code);
            w.code_row.set_visible(!pairing2);
            w.confirm_entry.set_text("");
            w.confirm_entry.set_visible(!pairing2);
            w.approve.set_visible(!pairing2);
            w.approve.set_sensitive(true);
            w.copy_link.set_visible(pairing2 && !scanned);
            w.link_entry.set_text("");
            w.link_entry.set_visible(pairing2 && !scanned);
            w.candidates.remove_all();
            w.candidates.set_visible(false);
            w.candidates.set_sensitive(true);
            w.new_code.set_visible(false);
            w.state.set_visible(false);
            w.stack.set_visible_child_name(ADD_DEVICE_SETUP_PAGE);
            state.shown.borrow_mut().clear();
            *state.picked.borrow_mut() = None;
            state.poll_in_flight.set(false);
            state.pick_in_flight.set(false);
            state.poll_error_shown.set(false);
            *offer_slot.borrow_mut() = offer;

            let (rem, formatted) = format_countdown(expires, now_unix_seconds());
            w.expiry.set_text(&if rem == 0 {
                "Expired".to_string()
            } else {
                format!("{WAITING_FOR_DEVICE} · expires in {formatted}")
            });

            if let Some(prev) = timers.borrow_mut().take() {
                prev.remove();
            }
            if let Some(prev) = polls.borrow_mut().take() {
                prev.remove();
            }
            if pairing2 {
                let poll_again = poll_once.clone();
                let src = glib::timeout_add_local(Duration::from_secs(HELLO_POLL_SECONDS), move || {
                    poll_again();
                    glib::ControlFlow::Continue
                });
                *polls.borrow_mut() = Some(src);
                poll_once();
            }
            let tick = w.clone();
            let timer_tick = timers.clone();
            let poll_tick = polls.clone();
            let src = glib::timeout_add_local(Duration::from_secs(1), move || {
                let (rem, formatted) = format_countdown(expires, now_unix_seconds());
                if rem == 0 {
                    let _ = timer_tick.borrow_mut().take();
                    if let Some(poll) = poll_tick.borrow_mut().take() {
                        poll.remove();
                    }
                    tick.expiry.set_text("Expired");
                    tick.qr_slot.set_visible(false);
                    tick.code_row.set_visible(false);
                    tick.confirm_entry.set_visible(false);
                    tick.approve.set_visible(false);
                    tick.copy_link.set_visible(false);
                    tick.link_entry.set_visible(false);
                    tick.candidates.set_visible(false);
                    tick.new_code.set_visible(true);
                    tick.stack.set_visible_child_name(ADD_DEVICE_SETUP_PAGE);
                    glib::ControlFlow::Break
                } else {
                    tick.expiry
                        .set_text(&format!("{WAITING_FOR_DEVICE} · expires in {formatted}"));
                    glib::ControlFlow::Continue
                }
            });
            *timers.borrow_mut() = Some(src);
        })
    };

    let first_offer = current_offer.borrow().clone();
    load_offer(first_offer);

    // These handlers reach their own widgets again through the closures they hold. They are cut when the sheet
    // closes, so that the widgets can be freed.
    let mut handlers: Vec<(gtk4::Widget, glib::SignalHandlerId)> = Vec::new();
    {
        let ctx_l = ctx.clone();
        let load_l = load_offer.clone();
        let state_l = widgets.state.clone();
        let use_link: Rc<dyn Fn(&str, bool)> = Rc::new(move |text: &str, show_problem: bool| {
            let Some(SyncLink::Pairing(link)) = parse_link(text) else {
                if show_problem {
                    state_l.set_text(NOT_A_PAIRING_LINK);
                    state_l.set_visible(true);
                }
                return;
            };
            match ctx_l.scanned_offer(&link) {
                Ok(offer) => load_l(offer),
                Err(err) => {
                    state_l.set_text(&err);
                    state_l.set_visible(true);
                }
            }
        });
        let on_enter = use_link.clone();
        handlers.push((
            widgets.link_entry.clone().upcast(),
            widgets
                .link_entry
                .connect_activate(move |entry| on_enter(&entry.text(), true)),
        ));
        handlers.push((
            widgets.link_entry.clone().upcast(),
            widgets
                .link_entry
                .connect_changed(move |entry| use_link(&entry.text(), false)),
        ));
    }

    {
        let ctx_n = ctx.clone();
        let load_n = load_offer.clone();
        let state_n = widgets.state.clone();
        handlers.push((
            widgets.new_code.clone().upcast(),
            widgets.new_code.connect_clicked(move |_| {
                let load_fresh = load_n.clone();
                let state_err = state_n.clone();
                ctx_n.start_add_device_offer(move |res| match res {
                    Ok(fresh) => load_fresh(fresh),
                    Err(err) => {
                        state_err.set_text(&err);
                        state_err.set_visible(true);
                    }
                });
            }),
        ));
    }

    {
        let abort_on_close = abort_slot.clone();
        let timer_on_close = timer_slot.clone();
        let poll_on_close = poll_slot.clone();
        sheet.connect_closed(move |_| {
            if let Some(handle) = abort_on_close.borrow_mut().take() {
                handle.abort();
            }
            if let Some(src) = timer_on_close.borrow_mut().take() {
                src.remove();
            }
            if let Some(src) = poll_on_close.borrow_mut().take() {
                src.remove();
            }
        });
    }

    let start_approval: Rc<dyn Fn(PairingApproval)> = {
        let ctx_a = ctx.clone();
        let offer_ref = current_offer;
        let sheet_c = sheet.downgrade();
        let parent_t = parent.downgrade();
        let w = widgets.clone();
        let abort_ref = abort_slot;
        let paired_cb = on_paired;
        Rc::new(move |approval: PairingApproval| {
            if let Some(prev) = abort_ref.borrow_mut().take() {
                prev.abort();
            }
            w.approve.set_sensitive(false);
            w.add_picked.set_sensitive(false);
            w.state.set_text(match approval {
                PairingApproval::Typed(_) => "Checking confirmation…",
                PairingApproval::Hello(_) => "Adding device…",
            });
            w.state.set_visible(true);

            let offer_c = offer_ref.borrow().clone();
            let sheet_done = sheet_c.clone();
            let parent_done = parent_t.clone();
            let w_cb = w.clone();
            let abort_done = abort_ref.clone();
            let on_paired_cb = paired_cb.clone();

            let handle = ctx_a.approve_add_device(offer_c, approval, move |progress| match progress {
                AddDeviceProgress::WaitingForDevice => {
                    w_cb.state
                        .set_text("Approval sent — waiting for new device to finish joining…");
                    w_cb.state.set_visible(true);
                }
                AddDeviceProgress::NoMatchYet => {
                    let _ = abort_done.borrow_mut().take();
                    w_cb.approve.set_sensitive(true);
                    w_cb.state.set_text("No matching confirmation yet");
                    w_cb.state.set_visible(true);
                }
                AddDeviceProgress::Paired(_) => {
                    let _ = abort_done.borrow_mut().take();
                    on_paired_cb();
                    if let Some(sheet) = sheet_done.upgrade() {
                        sheet.close();
                    }
                    if let Some(parent) = parent_done.upgrade() {
                        parent.add_toast(adw::Toast::new("Device added"));
                    }
                }
                AddDeviceProgress::Failed(err) => {
                    let _ = abort_done.borrow_mut().take();
                    w_cb.approve.set_sensitive(true);
                    w_cb.add_picked.set_sensitive(true);
                    w_cb.state.set_text(&err);
                    w_cb.state.set_visible(true);
                    if let Some(parent) = parent_done.upgrade() {
                        parent.add_toast(adw::Toast::new(&format!("Pairing failed: {err}")));
                    }
                }
            });
            *abort_ref.borrow_mut() = handle;
        })
    };

    {
        let approve_typed = start_approval.clone();
        let entry_c = widgets.confirm_entry.clone();
        handlers.push((
            widgets.approve.clone().upcast(),
            widgets.approve.connect_clicked(move |_| {
                let typed = entry_c.text().trim().to_string();
                if typed.is_empty() {
                    return;
                }
                approve_typed(PairingApproval::Typed(typed));
            }),
        ));
    }

    {
        let approve_picked = start_approval;
        let state = hellos;
        handlers.push((
            widgets.add_picked.clone().upcast(),
            widgets.add_picked.connect_clicked(move |_| {
                if let Some(hello) = state.picked.borrow().clone() {
                    approve_picked(PairingApproval::Hello(Box::new(hello)));
                }
            }),
        ));
    }

    {
        let handlers = RefCell::new(handlers);
        let candidates = widgets.candidates.clone();
        sheet.connect_closed(move |_| {
            for (widget, id) in handlers.take() {
                widget.disconnect(id);
            }
            candidates.remove_all();
        });
    }

    wrapper.append(&bx);
    sheet.set_child(Some(&wrapper));
    sheet.present(Some(parent));
}

/// Lists the devices that answered the code. The list is rebuilt only when a device came or went.
fn show_candidates(
    list: &gtk4::ListBox,
    state: &HelloState,
    found: Vec<PairingHello>,
    pick: &Rc<dyn Fn(PairingHello)>,
) {
    let unchanged = {
        let shown = state.shown.borrow();
        shown.len() == found.len()
            && shown
                .iter()
                .zip(&found)
                .all(|(known, next)| known.request_hash == next.request_hash)
    };
    if unchanged {
        return;
    }
    list.remove_all();
    for hello in &found {
        let row = adw::ActionRow::builder()
            .title(hello.name.as_str())
            .subtitle(platform_label(&hello.platform))
            .use_markup(false)
            .activatable(true)
            .build();
        let pick_row = pick.clone();
        let chosen = hello.clone();
        row.connect_activated(move |_| pick_row(chosen.clone()));
        list.append(&row);
    }
    list.set_visible(!found.is_empty());
    *state.shown.borrow_mut() = found;
}

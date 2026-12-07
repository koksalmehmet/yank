// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::app::{
    AddDeviceProgress, AppContext, JoinStep, ListedDevice, PairingApproval, RecoverySummary, SyncPersistence,
};
use crate::commands::{COMMAND_CATALOGUE, CommandId, PreferencesPageId};
use crate::config::{PANEL_COMMAND, RetentionDays, SyncMode};
use crate::storage::now_millis;
use crate::sync::crypto::{PairingHello, PairingOffer, normalize_server_address};
use crate::sync::links::{SyncLink, pairing_link, parse_link};
use crate::sync::now_unix_seconds;
use crate::sync::secret_store::{
    CustomHeader, MAX_CUSTOM_HEADERS, StoredHeaders, validate_custom_header,
    validate_custom_headers,
};
use crate::ui::{
    format_countdown, format_grouped_code, hold_confirm_button, key_cap_group, qr_code_widget,
    trigger_tokens,
};
use gtk4::gdk;
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

const SETTINGS_WIDTH: i32 = 740;
const SETTINGS_HEIGHT: i32 = 520;
const WAITING_FOR_DEVICE: &str = "Waiting for the other device";
const PASTE_LINK_PLACEHOLDER: &str = "Paste link";
const PASTE_LINK_LABEL: &str = "Link the other device shows";
const NOT_A_PAIRING_LINK: &str = "That is not a pairing link.";
const SCANNED_INSTRUCTION: &str = "Pick the other device when it shows up.";
const ADD_DEVICE_SETUP_PAGE: &str = "setup";
const ADD_DEVICE_CHECK_PAGE: &str = "check";
const ADD_DEVICE_QR_SIZE: i32 = 180;
const HELLO_POLL_SECONDS: u64 = 2;
/// The position of "New account" among the ways to connect, where Back leaves the invite form.
const NEW_ACCOUNT_METHOD: u32 = 0;
/// The position of "Invite link" among the ways to connect.
const INVITE_METHOD: u32 = 3;
const JOIN_TYPE_TITLE: &str = "Confirmation";
const JOIN_COMPARE_TITLE: &str = "Check that it shows the same number";
const CONNECT_TITLE: &str = "Connect";
const REMOVE_DEVICE_BODY: &str = "It stops syncing. Your other devices keep working.";
const REMOVE_MAKES_RECOVERY_KEY: &str = "Yank also makes your recovery key. Save it when it appears.";
const RECOVERY_KEY_KEPT: &str = "Your recovery key was made. Save it.";
const INVITE_TITLE: &str = "Connect to your Yank server";
const INVITE_HINT: &str = "Whoever runs the server sends this link. It works once.";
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
) -> adw::PreferencesDialog {
    let dialog = adw::PreferencesDialog::new();
    dialog.set_title("Yank settings");
    dialog.set_search_enabled(false);
    dialog.set_content_width(SETTINGS_WIDTH);
    dialog.set_content_height(SETTINGS_HEIGHT);

    dialog.add(&build_general_page(ctx, &dialog));
    dialog.add(&build_history_page(ctx, &dialog));
    dialog.add(&build_devices_page(ctx, &dialog));
    dialog.add(&build_commands_page(ctx, &dialog));

    if let Some(page_id) = initial_page {
        dialog.set_visible_page_name(page_id.name());
    }

    dialog.present(parent);
    if let Some(recovery_key) = ctx.unsaved_recovery_key() {
        show_recovery_key_sheet(&dialog, ctx, &recovery_key);
    }
    dialog
}

fn page_for(id: PreferencesPageId) -> adw::PreferencesPage {
    adw::PreferencesPage::builder()
        .name(id.name())
        .title(id.title())
        .icon_name(id.icon_name())
        .build()
}

fn build_general_page(ctx: &AppContext, dialog: &adw::PreferencesDialog) -> adw::PreferencesPage {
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
        let dlg = dialog.clone();
        copy_command.connect_clicked(move |_| {
            let msg = if ctx_c.clipboard.copy_text(PANEL_COMMAND) {
                "Copied"
            } else {
                "Could not copy the command"
            };
            dlg.add_toast(adw::Toast::new(msg));
        });
    }
    yank_key_row.add_suffix(&copy_command);
    keys_group.add(&yank_key_row);

    let setup_row = adw::ButtonRow::builder().title("Change key…").build();
    {
        let ctx_f = ctx.clone();
        let dlg = dialog.clone();
        setup_row.connect_activated(move |_| {
            dlg.close();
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

    page
}

fn build_history_page(ctx: &AppContext, dialog: &adw::PreferencesDialog) -> adw::PreferencesPage {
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
        let dlg = dialog.clone();
        let prev_ret = Rc::new(Cell::new(initial_retention));
        let suppress = Rc::new(Cell::new(false));
        retention_row.connect_selected_notify(move |row| {
            if suppress.get() {
                return;
            }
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

    let excluded = ctx.settings.borrow().excluded_apps.join(", ");
    let excluded_row = adw::EntryRow::builder()
        .title("Never keep from")
        .text(&excluded)
        .show_apply_button(true)
        .build();
    {
        let ctx_e = ctx.clone();
        let dlg = dialog.clone();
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
            dlg.add_toast(adw::Toast::new("Saved"));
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
        let dlg = dialog.clone();
        clear_row.connect_activated(move |_| {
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

    page
}

fn build_commands_page(ctx: &AppContext, dialog: &adw::PreferencesDialog) -> adw::PreferencesPage {
    let page = page_for(PreferencesPageId::Commands);
    let group = adw::PreferencesGroup::new();
    for spec in COMMAND_CATALOGUE
        .iter()
        .filter(|spec| !COMMANDS_WITH_OWN_CONTROL.contains(&spec.id))
    {
        let row = adw::ActionRow::builder().title(spec.title).build();
        let run = gtk4::Button::with_label("Run");
        run.set_valign(gtk4::Align::Center);
        run.update_property(&[gtk4::accessible::Property::Label(&format!("Run {}", spec.title))]);
        let ctx_r = ctx.clone();
        let dlg = dialog.clone();
        let command = spec.id;
        run.connect_clicked(move |_| {
            if command == CommandId::OpenFirstRun {
                dlg.close();
            }
            ctx_r.run_command(command);
        });
        row.add_suffix(&run);
        group.add(&row);
    }
    page.add(&group);
    page
}

fn build_devices_page(ctx: &AppContext, dialog: &adw::PreferencesDialog) -> adw::PreferencesPage {
    let page = page_for(PreferencesPageId::Devices);

    let server_group = adw::PreferencesGroup::builder().title("Server").build();

    let mode_model = gtk4::StringList::new(&["Off", "Your server"]);
    let mode_row = adw::ComboRow::builder()
        .title("Sync")
        .model(&mode_model)
        .selected(match ctx.settings.borrow().sync_mode {
            SyncMode::Off => 0,
            SyncMode::SelfHosted => 1,
        })
        .build();

    let addr_row = adw::EntryRow::builder()
        .title("Server")
        .text(&ctx.settings.borrow().sync_server_address)
        .build();

    let web_client_row = adw::EntryRow::builder()
        .title("Web client address")
        .text(&ctx.settings.borrow().web_client_address)
        .show_apply_button(true)
        .build();
    {
        let ctx_w = ctx.clone();
        let dlg = dialog.clone();
        web_client_row.connect_apply(move |entry| {
            let value = entry.text().to_string();
            match ctx_w.set_web_client_address(&value) {
                Ok(saved) => {
                    if saved != value {
                        entry.set_text(&saved);
                    }
                    let msg = if saved.is_empty() {
                        "Web client address cleared"
                    } else {
                        "Web client address saved"
                    };
                    dlg.add_toast(adw::Toast::new(msg));
                }
                Err(err) => {
                    dlg.add_toast(adw::Toast::new(&err));
                }
            }
        });
    }

    let status_row = adw::ActionRow::builder()
        .title("Status")
        .subtitle(ctx.sync_status_text())
        .use_markup(false)
        .build();
    let sync_now_btn = gtk4::Button::with_label("Sync now");
    sync_now_btn.set_valign(gtk4::Align::Center);
    {
        let ctx_s = ctx.clone();
        let dlg = dialog.clone();
        sync_now_btn.connect_clicked(move |_| {
            if !ctx_s.has_active_sync() {
                dlg.add_toast(adw::Toast::new("Connect to a sync server first"));
                return;
            }
            ctx_s.run_command(CommandId::SyncNow);
            dlg.add_toast(adw::Toast::new("Sync requested"));
        });
    }
    status_row.add_suffix(&sync_now_btn);

    server_group.add(&mode_row);
    server_group.add(&addr_row);
    server_group.add(&web_client_row);
    server_group.add(&status_row);
    page.add(&server_group);

    let headers_section = HeadersSection::new(ctx, dialog, &addr_row);
    page.add(&headers_section.group);

    let connect_group = adw::PreferencesGroup::builder().title(CONNECT_TITLE).build();

    let method_model = gtk4::StringList::new(&[
        "New account",
        "Join with a code",
        "Use recovery key",
        "Invite link",
    ]);
    let method_row = adw::ComboRow::builder()
        .title("Method")
        .model(&method_model)
        .selected(0)
        .build();
    connect_group.add(&method_row);

    let enrol_row = adw::PasswordEntryRow::new();
    enrol_row.set_title("Enrol token");
    connect_group.add(&enrol_row);

    let pair_row = adw::EntryRow::builder()
        .title("Pairing code")
        .visible(false)
        .build();
    connect_group.add(&pair_row);

    let recovery_row = adw::PasswordEntryRow::new();
    recovery_row.set_title("Recovery key");
    recovery_row.set_visible(false);
    connect_group.add(&recovery_row);

    let invite_row = adw::EntryRow::builder().title("Invite link").visible(false).build();
    connect_group.add(&invite_row);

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
        let dlg_cp = dialog.clone();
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
            } else {
                dlg_cp.add_toast(adw::Toast::new("Could not copy confirmation code"));
            }
        });
    }
    pair_confirm_row.add_suffix(&copy_confirm_btn);
    connect_group.add(&pair_confirm_row);

    let submit_btn = gtk4::Button::with_label("Create account");
    submit_btn.add_css_class("suggested-action");
    submit_btn.add_css_class("yank-primary-btn");
    submit_btn.set_valign(gtk4::Align::Center);
    let back_btn = gtk4::Button::with_label("Back");
    back_btn.set_valign(gtk4::Align::Center);
    back_btn.set_visible(false);
    {
        let method_row = method_row.clone();
        back_btn.connect_clicked(move |_| method_row.set_selected(NEW_ACCOUNT_METHOD));
    }
    let submit_row = adw::ActionRow::builder().title("Account").build();
    submit_row.add_suffix(&back_btn);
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

    let rebuild_devices: Rc<dyn Fn()> = {
        let ctx_d = ctx.clone();
        let group = devices_group.clone();
        let rows_slot = device_rows.clone();
        let key_slot = device_snapshot_key.clone();
        let add_row = add_device_row.clone();
        let dlg_d = dialog.clone();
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
                        remove_btn.connect_clicked(move |_| confirm_device_removal(&dlg_r, &ctx_r, &target));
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
        let dlg = dialog.clone();
        let refresh_devs = rebuild_devices.clone();
        add_device_row.connect_activated(move |_| {
            let ctx_sheet = ctx_add.clone();
            let dlg_sheet = dlg.clone();
            let refresh_sheet = refresh_devs.clone();
            ctx_add.start_add_device_offer(move |res| match res {
                Ok(offer) => show_add_device_sheet(&dlg_sheet, &ctx_sheet, offer, refresh_sheet),
                Err(err) => dlg_sheet.add_toast(adw::Toast::new(&err)),
            });
        });
    }

    let apply_method_fields: Rc<dyn Fn(u32)> = {
        let enrol_r = enrol_row.clone();
        let pair_r = pair_row.clone();
        let rec_r = recovery_row.clone();
        let submit_b = submit_btn.clone();
        let err_r = connect_error_row.clone();
        let confirm_r = pair_confirm_row.clone();
        let invite_r = invite_row.clone();
        let back_b = back_btn.clone();
        let group_r = connect_group.clone();
        Rc::new(move |idx| {
            enrol_r.set_visible(idx == 0);
            pair_r.set_visible(idx == 1);
            rec_r.set_visible(idx == 2);
            invite_r.set_visible(idx == INVITE_METHOD);
            back_b.set_visible(idx == INVITE_METHOD);
            let invite_selected = idx == INVITE_METHOD;
            group_r.set_title(if invite_selected { INVITE_TITLE } else { CONNECT_TITLE });
            group_r.set_description(if invite_selected { Some(INVITE_HINT) } else { None });
            err_r.set_visible(false);
            if idx != 1 {
                confirm_r.set_visible(false);
            }
            submit_b.set_label(match idx {
                1 => "Join",
                2 => "Use recovery key",
                INVITE_METHOD => "Connect",
                _ => "Create account",
            });
        })
    };
    {
        let apply = apply_method_fields.clone();
        method_row.connect_selected_notify(move |row| {
            apply(row.selected());
        });
    }

    let apply_sync_visibility: Rc<dyn Fn(bool)> = {
        let ctx_v = ctx.clone();
        let addr_r = addr_row.clone();
        let web_r = web_client_row.clone();
        let status_r = status_row.clone();
        let headers_s = headers_section.clone();
        let conn_g = connect_group.clone();
        let dev_g = devices_group.clone();
        let refresh_devs = rebuild_devices.clone();
        let refresh_recovery = refresh_recovery.clone();
        Rc::new(move |self_hosted: bool| {
            let connected = self_hosted && ctx_v.has_active_sync();
            addr_r.set_visible(self_hosted);
            addr_r.set_editable(!connected);
            web_r.set_visible(connected);
            status_r.set_visible(connected);
            headers_s.group.set_visible(self_hosted);
            conn_g.set_visible(self_hosted && !connected);
            dev_g.set_visible(connected);
            refresh_recovery();
            if connected {
                addr_r.set_text(&ctx_v.settings.borrow().sync_server_address);
                refresh_devs();
            }
            if self_hosted {
                headers_s.load();
            } else {
                headers_s.clear();
                status_r.set_subtitle("Off");
            }
        })
    };

    {
        let ctx_sub = ctx.clone();
        let method_r = method_row.clone();
        let addr_r = addr_row.clone();
        let enrol_r = enrol_row.clone();
        let pair_r = pair_row.clone();
        let rec_r = recovery_row.clone();
        let invite_r = invite_row.clone();
        let err_r = connect_error_row.clone();
        let confirm_r = pair_confirm_row.clone();
        let copy_confirm_btn = copy_confirm_btn.clone();
        let confirm_code = pair_confirm_code.clone();
        let confirm_timer = pair_confirm_timer.clone();
        let dlg = dialog.clone();
        let apply_vis = apply_sync_visibility.clone();
        let busy = Rc::new(Cell::new(false));
        submit_btn.connect_clicked(move |btn| {
            if busy.get() {
                return;
            }
            let server = addr_r.text().trim().to_string();
            err_r.set_visible(false);
            match method_r.selected() {
                0 => {
                    let token = enrol_r.text().trim().to_string();
                    if server.is_empty() || token.is_empty() {
                        err_r.set_subtitle("Enter a server address and enrol token.");
                        err_r.set_visible(true);
                        return;
                    }
                    busy.set(true);
                    btn.set_sensitive(false);
                    btn.set_label("Creating account…");
                    ctx_sub.enroll_account(
                        server,
                        token,
                        enrollment_handler(
                            btn,
                            &busy,
                            &err_r,
                            &dlg,
                            &ctx_sub,
                            &apply_vis,
                            "Create account",
                        ),
                    );
                }
                1 => {
                    let typed = pair_r.text().trim().to_string();
                    let (server, code) = match parse_link(&typed) {
                        Some(SyncLink::Pairing(link)) => {
                            addr_r.set_text(&link.server_address);
                            (link.server_address, link.code)
                        }
                        Some(SyncLink::Invite(_)) => {
                            err_r.set_subtitle("That is an invite link. Choose Invite link to use it.");
                            err_r.set_visible(true);
                            return;
                        }
                        None => (server, typed),
                    };
                    if server.is_empty() || code.is_empty() {
                        err_r.set_subtitle("Enter a server address and pairing code.");
                        err_r.set_visible(true);
                        return;
                    }
                    busy.set(true);
                    btn.set_sensitive(false);
                    btn.set_label("Joining…");
                    let btn_conf = btn.clone();
                    let busy_conf = busy.clone();
                    let err_conf = err_r.clone();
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
                        move |res| match res {
                            Ok(step) => {
                                show_join_step(&stat_conf, &copy_conf, &code_slot, &timer_slot, step);
                            }
                            Err(err) => {
                                busy_conf.set(false);
                                btn_conf.set_sensitive(true);
                                btn_conf.set_label("Join");
                                err_conf.set_subtitle(&err);
                                err_conf.set_visible(true);
                            }
                        },
                        move |res| {
                            busy_done.set(false);
                            btn_done.set_sensitive(true);
                            btn_done.set_label("Join");
                            if let Some(prev) = timer_done.borrow_mut().take() {
                                prev.remove();
                            }
                            match res {
                                Ok(SyncPersistence::Durable) => {
                                    stat_done.set_visible(false);
                                    vis_done(true);
                                    dlg_done.add_toast(adw::Toast::new("Device paired and syncing"));
                                }
                                Ok(SyncPersistence::SessionOnly(reason)) => {
                                    stat_done.set_visible(false);
                                    vis_done(true);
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
                INVITE_METHOD => {
                    let Some(SyncLink::Invite(invite)) = parse_link(invite_r.text().trim()) else {
                        err_r.set_subtitle("That is not an invite link.");
                        err_r.set_visible(true);
                        return;
                    };
                    addr_r.set_text(&invite.server_address);
                    busy.set(true);
                    btn.set_sensitive(false);
                    btn.set_label("Connecting…");
                    ctx_sub.enroll_with_invite(
                        invite,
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
                _ => {
                    let key = rec_r.text().trim().to_string();
                    if server.is_empty() || key.is_empty() {
                        err_r.set_subtitle("Enter a server address and recovery key.");
                        err_r.set_visible(true);
                        return;
                    }
                    busy.set(true);
                    btn.set_sensitive(false);
                    btn.set_label("Recovering…");
                    let btn_c = btn.clone();
                    let busy_c = busy.clone();
                    let err_c = err_r.clone();
                    let dlg_res = dlg.clone();
                    let vis_c = apply_vis.clone();
                    ctx_sub.join_with_recovery(server, key, move |res| {
                        busy_c.set(false);
                        btn_c.set_sensitive(true);
                        btn_c.set_label("Use recovery key");
                        match res {
                            Ok(SyncPersistence::Durable) => {
                                vis_c(true);
                                dlg_res.add_toast(adw::Toast::new("Connected to sync server"));
                            }
                            Ok(SyncPersistence::SessionOnly(reason)) => {
                                vis_c(true);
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
        let status_weak = status_row.downgrade();
        let ctx_poll = ctx.clone();
        let refresh_devs = rebuild_devices.clone();
        let refresh_recovery = refresh_recovery.clone();
        glib::timeout_add_local(Duration::from_millis(500), move || {
            let Some(row) = status_weak.upgrade() else {
                return glib::ControlFlow::Break;
            };
            let current = ctx_poll.sync_status_text();
            if row.subtitle().as_deref() != Some(current.as_str()) {
                row.set_subtitle(&current);
            }
            if ctx_poll.has_active_sync() {
                refresh_devs();
            }
            refresh_recovery();
            glib::ControlFlow::Continue
        });
    }

    let is_self_hosted = matches!(ctx.settings.borrow().sync_mode, SyncMode::SelfHosted);
    apply_sync_visibility(is_self_hosted);

    {
        let ctx_m = ctx.clone();
        let dlg = dialog.clone();
        let vis = apply_sync_visibility;
        let suppress = Rc::new(Cell::new(false));
        mode_row.connect_selected_notify(move |r| {
            if suppress.get() {
                return;
            }
            let show = r.selected() == 1;
            if show {
                vis(true);
                return;
            }
            if !ctx_m.has_active_sync() {
                vis(false);
                return;
            }
            let alert = adw::AlertDialog::new(
                Some("Turn off server sync?"),
                Some(
                    "This computer leaves the account. Your clips stay on this computer. To sync again, add it with a pairing code or your recovery key.",
                ),
            );
            alert.add_response("cancel", "Cancel");
            alert.add_response("confirm", "Turn off");
            alert.set_response_appearance("confirm", adw::ResponseAppearance::Destructive);
            alert.set_default_response(Some("cancel"));
            alert.set_close_response("cancel");
            let ctx_c = ctx_m.clone();
            let row_c = r.clone();
            let vis_c = vis.clone();
            let sup_c = suppress.clone();
            alert.connect_response(None, move |_dlg, response| {
                if response == "confirm" {
                    ctx_c.disconnect_sync();
                    vis_c(false);
                } else {
                    sup_c.set(true);
                    row_c.set_selected(1);
                    sup_c.set(false);
                }
            });
            alert.present(Some(&dlg));
        });
    }

    page
}

#[derive(Clone)]
struct HeadersSection {
    group: adw::PreferencesGroup,
    add_row: adw::ButtonRow,
    error_row: adw::ActionRow,
    rows: Rc<RefCell<Vec<adw::ActionRow>>>,
    stored: Rc<RefCell<StoredHeaders>>,
    loaded: Rc<Cell<bool>>,
    load_generation: Rc<Cell<u64>>,
    addr_row: adw::EntryRow,
    ctx: AppContext,
    dialog: adw::PreferencesDialog,
}

impl HeadersSection {
    fn new(ctx: &AppContext, dialog: &adw::PreferencesDialog, addr_row: &adw::EntryRow) -> Self {
        let group = adw::PreferencesGroup::builder().title("Headers").build();
        let add_row = adw::ButtonRow::builder().title("Add header…").build();
        let error_row = adw::ActionRow::builder()
            .title("Saved headers could not be read")
            .use_markup(false)
            .visible(false)
            .build();
        let retry_btn = gtk4::Button::with_label("Retry");
        retry_btn.add_css_class("flat");
        retry_btn.set_valign(gtk4::Align::Center);
        error_row.add_suffix(&retry_btn);
        let discard_btn = gtk4::Button::with_label("Remove saved headers");
        discard_btn.add_css_class("flat");
        discard_btn.add_css_class("destructive-action");
        discard_btn.set_valign(gtk4::Align::Center);
        error_row.add_suffix(&discard_btn);
        group.add(&error_row);
        group.add(&add_row);
        let section = Self {
            group,
            add_row: add_row.clone(),
            error_row,
            rows: Rc::new(RefCell::new(Vec::new())),
            stored: Rc::new(RefCell::new(StoredHeaders::default())),
            loaded: Rc::new(Cell::new(false)),
            load_generation: Rc::new(Cell::new(0)),
            addr_row: addr_row.clone(),
            ctx: ctx.clone(),
            dialog: dialog.clone(),
        };
        {
            let sec = section.clone();
            add_row.connect_activated(move |_| {
                sec.open_editor(None);
            });
        }
        {
            let sec = section.clone();
            retry_btn.connect_clicked(move |_| {
                sec.load();
            });
        }
        {
            let sec = section.clone();
            discard_btn.connect_clicked(move |_| {
                sec.discard_unreadable();
            });
        }
        {
            let sec = section.clone();
            addr_row.connect_changed(move |_| {
                sec.rebuild_rows();
            });
        }
        section
    }

    fn current_server(&self) -> Option<String> {
        normalize_server_address(self.addr_row.text().as_str()).ok()
    }

    fn current_headers(&self) -> Vec<CustomHeader> {
        match self.current_server() {
            Some(server) => self.stored.borrow().for_server(&server),
            None => Vec::new(),
        }
    }

    fn load(&self) {
        self.loaded.set(false);
        self.error_row.set_visible(false);
        self.rebuild_rows();
        let generation = self.load_generation.get().wrapping_add(1);
        self.load_generation.set(generation);
        let sec = self.clone();
        self.ctx.load_custom_headers(move |result| match result {
            _ if sec.load_generation.get() != generation => {}
            Ok(stored) => {
                *sec.stored.borrow_mut() = stored;
                sec.loaded.set(true);
                sec.rebuild_rows();
            }
            Err(err) => {
                sec.error_row.set_subtitle(&err);
                sec.error_row.set_visible(true);
                sec.rebuild_rows();
            }
        });
    }

    fn discard_unreadable(&self) {
        let sec = self.clone();
        self.ctx.discard_custom_headers(move |res| match res {
            Ok(()) => sec.load(),
            Err(reason) => sec.error_row.set_subtitle(&reason),
        });
    }

    fn clear(&self) {
        *self.stored.borrow_mut() = StoredHeaders::default();
        self.rebuild_rows();
    }

    fn rebuild_rows(&self) {
        let mut existing = self.rows.borrow_mut();
        for row in existing.drain(..) {
            self.group.remove(&row);
        }
        self.group.remove(&self.add_row);

        let server = self.current_server();
        let snapshot = self.current_headers();
        let other_server = {
            let stored = self.stored.borrow();
            (!stored.headers.is_empty() && Some(&stored.server) != server.as_ref())
                .then(|| stored.server.clone())
        };
        let description = match (&server, other_server) {
            (None, _) => "Enter the server address first.".to_string(),
            (Some(_), Some(other)) => format!(
                "Sent with every request to this server. Adding a header replaces the headers saved for {other}."
            ),
            (Some(_), None) => "Sent with every request to this server.".to_string(),
        };
        self.group.set_description(Some(&description));

        let editable = self.loaded.get() && server.is_some();
        for (index, header) in snapshot.iter().enumerate() {
            let row = adw::ActionRow::builder()
                .title(&header.name)
                .use_markup(false)
                .build();

            let edit_btn = gtk4::Button::from_icon_name("document-edit-symbolic");
            edit_btn.add_css_class("flat");
            edit_btn.set_valign(gtk4::Align::Center);
            edit_btn.set_tooltip_text(Some("Edit header"));
            edit_btn.update_property(&[gtk4::accessible::Property::Label("Edit header")]);
            edit_btn.set_sensitive(editable);
            {
                let sec = self.clone();
                edit_btn.connect_clicked(move |_| {
                    sec.open_editor(Some(index));
                });
            }
            row.add_suffix(&edit_btn);

            let remove_btn = gtk4::Button::from_icon_name("user-trash-symbolic");
            remove_btn.add_css_class("flat");
            remove_btn.set_valign(gtk4::Align::Center);
            remove_btn.set_tooltip_text(Some("Remove header"));
            remove_btn.update_property(&[gtk4::accessible::Property::Label("Remove header")]);
            remove_btn.set_sensitive(editable);
            {
                let sec = self.clone();
                remove_btn.connect_clicked(move |_| {
                    sec.remove_at(index);
                });
            }
            row.add_suffix(&remove_btn);

            self.group.add(&row);
            existing.push(row);
        }

        self.add_row
            .set_sensitive(editable && snapshot.len() < MAX_CUSTOM_HEADERS);
        self.group.add(&self.add_row);
    }

    fn remove_at(&self, index: usize) {
        let mut list = self.current_headers();
        if index >= list.len() {
            return;
        }
        list.remove(index);
        self.persist(list);
    }

    fn persist(&self, headers: Vec<CustomHeader>) {
        let Some(server) = self.current_server() else {
            return;
        };
        *self.stored.borrow_mut() = StoredHeaders {
            server: server.clone(),
            headers: headers.clone(),
        };
        self.rebuild_rows();
        let dlg = self.dialog.clone();
        self.ctx
            .save_custom_headers(server, headers, move |res| match res {
                Ok(Some(SyncPersistence::Durable)) | Ok(None) => {}
                Ok(Some(SyncPersistence::SessionOnly(reason))) => {
                    dlg.add_toast(adw::Toast::new(&format!(
                        "Headers saved for this session only — keyring unavailable ({reason})"
                    )));
                }
                Err(err) => {
                    dlg.add_toast(adw::Toast::new(&err));
                }
            });
    }

    fn open_editor(&self, edit_index: Option<usize>) {
        if !self.loaded.get() || self.current_server().is_none() {
            return;
        }
        let existing = edit_index.and_then(|idx| self.current_headers().get(idx).cloned());
        if edit_index.is_some() && existing.is_none() {
            return;
        }
        if edit_index.is_none() && self.current_headers().len() >= MAX_CUSTOM_HEADERS {
            self.dialog
                .add_toast(adw::Toast::new("At most 8 headers are allowed."));
            return;
        }

        let sheet = adw::Dialog::builder()
            .title(if existing.is_some() {
                "Edit header"
            } else {
                "Add header"
            })
            .content_width(420)
            .build();

        let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        wrapper.append(&adw::HeaderBar::new());

        let bx = gtk4::Box::new(gtk4::Orientation::Vertical, 12);
        bx.set_margin_top(16);
        bx.set_margin_bottom(20);
        bx.set_margin_start(24);
        bx.set_margin_end(24);

        let fields_group = adw::PreferencesGroup::new();
        let name_row = adw::EntryRow::builder()
            .title("Name")
            .text(existing.as_ref().map(|h| h.name.as_str()).unwrap_or(""))
            .build();
        let value_row = adw::PasswordEntryRow::new();
        value_row.set_title(if existing.is_some() {
            "Value (leave blank to keep)"
        } else {
            "Value"
        });
        fields_group.add(&name_row);
        fields_group.add(&value_row);
        bx.append(&fields_group);

        let err_lbl = gtk4::Label::new(None);
        err_lbl.add_css_class("error");
        err_lbl.set_wrap(true);
        err_lbl.set_halign(gtk4::Align::Start);
        err_lbl.set_visible(false);
        bx.append(&err_lbl);

        let actions = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        let spacer = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
        spacer.set_hexpand(true);
        actions.append(&spacer);

        let cancel_btn = gtk4::Button::with_label("Cancel");
        {
            let sheet_c = sheet.clone();
            cancel_btn.connect_clicked(move |_| {
                sheet_c.close();
            });
        }
        actions.append(&cancel_btn);

        let save_btn = gtk4::Button::with_label("Save");
        save_btn.add_css_class("suggested-action");
        save_btn.add_css_class("yank-primary-btn");
        {
            let sec = self.clone();
            let name_r = name_row.clone();
            let val_r = value_row.clone();
            let err_l = err_lbl.clone();
            let sheet_s = sheet.clone();
            let prev_value = existing.map(|h| h.value);
            save_btn.connect_clicked(move |_| {
                let name = name_r.text().to_string();
                let typed_value = val_r.text().to_string();
                let value = if typed_value.is_empty() {
                    prev_value.clone().unwrap_or_default()
                } else {
                    typed_value
                };
                if let Err(msg) = validate_custom_header(&name, &value) {
                    err_l.set_text(msg);
                    err_l.set_visible(true);
                    return;
                }
                let mut next = sec.current_headers();
                match edit_index {
                    Some(idx) if idx < next.len() => {
                        next[idx] = CustomHeader { name, value };
                    }
                    None if next.len() < MAX_CUSTOM_HEADERS => {
                        next.push(CustomHeader { name, value });
                    }
                    _ => {
                        err_l.set_text("At most 8 headers are allowed.");
                        err_l.set_visible(true);
                        return;
                    }
                }
                if let Err(msg) = validate_custom_headers(&next) {
                    err_l.set_text(msg);
                    err_l.set_visible(true);
                    return;
                }
                sec.persist(next);
                sheet_s.close();
            });
        }
        actions.append(&save_btn);
        bx.append(&actions);

        wrapper.append(&bx);
        sheet.set_child(Some(&wrapper));
        sheet.present(Some(&self.dialog));
    }
}

const MICROSECONDS_PER_SECOND: i64 = 1_000_000;
const DEVICE_REACHABLE_SECONDS: i64 = 24 * 60 * 60;

/// How a device row ends: "Up to date", "Can’t reach it since 4 Dec", or its platform when the server has not seen it.
fn device_status(device: &ListedDevice, now_seconds: i64) -> String {
    if device.needs_pair_again {
        return "Needs to pair again".to_string();
    }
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

/// The "Recovery key" row of the Devices page: when it was saved, and a way to make a new one.
/// Returns what refreshes it from the last device list.
fn build_recovery_group(ctx: &AppContext, dialog: &adw::PreferencesDialog, page: &adw::PreferencesPage) -> Rc<dyn Fn()> {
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
            group.set_visible(ctx.has_active_sync() && summary.available);
            row.set_subtitle(&recovery_status(&summary));
            button.set_label(if summary.has_own { "Make a new one…" } else { "Set up a separate one…" });
            button.set_sensitive(!busy.get());
        })
    };
    {
        let ctx = ctx.clone();
        let dialog = dialog.clone();
        let refresh = refresh.clone();
        button.connect_clicked(move |_| {
            let replace = ctx.recovery_summary().has_own;
            if !replace {
                make_recovery_key(&ctx, &dialog, &busy, &refresh, false);
                return;
            }
            let alert = adw::AlertDialog::new(
                Some("Make a new recovery key?"),
                Some("The old one stops working. Yank shows the new one once."),
            );
            alert.add_response("cancel", "Cancel");
            alert.add_response("confirm", "Make a new one");
            alert.set_response_appearance("confirm", adw::ResponseAppearance::Destructive);
            alert.set_default_response(Some("cancel"));
            alert.set_close_response("cancel");
            let ctx = ctx.clone();
            let parent = dialog.clone();
            let busy = busy.clone();
            let refresh = refresh.clone();
            alert.connect_response(None, move |_, response| {
                if response == "confirm" {
                    make_recovery_key(&ctx, &parent, &busy, &refresh, true);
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
    dialog: &adw::PreferencesDialog,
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
    parent: &adw::PreferencesDialog,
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
        let key_str = recovery_key.to_string();
        let err_l = copy_err;
        let btn_c = copy_btn.clone();
        Rc::new(move || {
            if ctx_c.clipboard.copy_sensitive_text(&key_str) {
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
fn confirm_device_removal(dialog: &adw::PreferencesDialog, ctx: &AppContext, device: &ListedDevice) {
    let preview = ctx.removal_preview(&device.id);
    let mut body = REMOVE_DEVICE_BODY.to_string();
    if preview.makes_recovery_key {
        body.push(' ');
        body.push_str(REMOVE_MAKES_RECOVERY_KEY);
    }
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
    dialog: &adw::PreferencesDialog,
    ctx: &AppContext,
    apply_visibility: &Rc<dyn Fn(bool)>,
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
                apply_visibility(true);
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
    parent: &adw::PreferencesDialog,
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
        let parent_t = parent.clone();
        copy_code_btn.connect_clicked(move |btn| {
            let code = offer_ref.borrow().pairing_code.clone();
            if ctx_cp.clipboard.copy_sensitive_text(&code) {
                btn.set_label("Copied");
                let btn_reset = btn.clone();
                glib::timeout_add_local_once(Duration::from_secs(2), move || {
                    btn_reset.set_label("Copy");
                });
            } else {
                parent_t.add_toast(adw::Toast::new("Could not copy pairing code"));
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
        let parent_t = parent.clone();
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
            } else {
                parent_t.add_toast(adw::Toast::new("Could not copy link"));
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
        let sheet_c = sheet.clone();
        cancel_btn.connect_clicked(move |_| {
            sheet_c.close();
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
        let sheet_c = sheet.clone();
        dont_add_btn.connect_clicked(move |_| {
            sheet_c.close();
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
        widgets
            .link_entry
            .connect_activate(move |entry| on_enter(&entry.text(), true));
        widgets
            .link_entry
            .connect_changed(move |entry| use_link(&entry.text(), false));
    }

    {
        let ctx_n = ctx.clone();
        let load_n = load_offer.clone();
        let state_n = widgets.state.clone();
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
        });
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
        let sheet_c = sheet.clone();
        let parent_t = parent.clone();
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
                AddDeviceProgress::Paired(dev) => {
                    let _ = abort_done.borrow_mut().take();
                    on_paired_cb();
                    sheet_done.close();
                    parent_done.add_toast(adw::Toast::new(&format!(
                        "Device paired: {} ({})",
                        dev.name,
                        platform_label(&dev.platform)
                    )));
                }
                AddDeviceProgress::Failed(err) => {
                    let _ = abort_done.borrow_mut().take();
                    w_cb.approve.set_sensitive(true);
                    w_cb.add_picked.set_sensitive(true);
                    w_cb.state.set_text(&err);
                    w_cb.state.set_visible(true);
                    parent_done.add_toast(adw::Toast::new(&format!("Pairing failed: {err}")));
                }
            });
            *abort_ref.borrow_mut() = handle;
        })
    };

    {
        let approve_typed = start_approval.clone();
        let entry_c = widgets.confirm_entry.clone();
        widgets.approve.connect_clicked(move |_| {
            let typed = entry_c.text().trim().to_string();
            if typed.is_empty() {
                return;
            }
            approve_typed(PairingApproval::Typed(typed));
        });
    }

    {
        let approve_picked = start_approval;
        let state = hellos;
        widgets.add_picked.connect_clicked(move |_| {
            if let Some(hello) = state.picked.borrow().clone() {
                approve_picked(PairingApproval::Hello(Box::new(hello)));
            }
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

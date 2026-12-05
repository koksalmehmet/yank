// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::app::{AddDeviceProgress, AppContext, SyncPersistence};
use crate::commands::{CommandId, PreferencesPageId};
use crate::config::{
    APP_VERSION, AccentChoice, AppSortOrder, AppearanceMode, RetentionDays, SyncMode, data_dir,
};
use crate::sync::crypto::normalize_server_address;
use crate::sync::secret_store::{
    CustomHeader, MAX_CUSTOM_HEADERS, StoredHeaders, validate_custom_header,
    validate_custom_headers,
};
use crate::ui::{app_icon_widget, key_cap_group, qr_code_widget, wordmark_widget};
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

pub fn present_preferences(
    parent: Option<&gtk4::Widget>,
    ctx: &AppContext,
    initial_page: Option<PreferencesPageId>,
) {
    let dialog = adw::PreferencesDialog::new();
    dialog.set_title("Preferences");
    dialog.set_search_enabled(true);
    dialog.set_content_width(740);
    dialog.set_content_height(520);

    let general = build_general_page(ctx, &dialog);
    let clipboard = build_clipboard_page(ctx, &dialog);
    let launcher = build_launcher_page(ctx);
    let sync = build_sync_page(ctx, &dialog);
    let about = build_about_page(ctx, &dialog);

    dialog.add(&general);
    dialog.add(&clipboard);
    dialog.add(&launcher);
    dialog.add(&sync);
    dialog.add(&about);

    if let Some(page_id) = initial_page {
        dialog.set_visible_page_name(page_id.name());
    }

    dialog.present(parent);
}

fn build_general_page(ctx: &AppContext, dialog: &adw::PreferencesDialog) -> adw::PreferencesPage {
    let page = adw::PreferencesPage::builder()
        .name(PreferencesPageId::General.name())
        .title(PreferencesPageId::General.title())
        .icon_name("preferences-system-symbolic")
        .build();

    let keys_group = adw::PreferencesGroup::builder().title("Keys").build();

    let portal_status = ctx.portal_status.borrow().clone();
    let launcher_sub = match portal_status.launcher_trigger() {
        Some(trigger) => format!("Desktop portal ({trigger})"),
        None => "Bind yank --launcher in desktop keyboard settings".to_string(),
    };
    let clipboard_sub = match portal_status.clipboard_trigger() {
        Some(trigger) => format!("Desktop portal ({trigger})"),
        None => "Bind yank --clipboard in desktop keyboard settings".to_string(),
    };

    let yank_key_row = adw::ActionRow::builder()
        .title("Yank key")
        .subtitle(&launcher_sub)
        .build();
    yank_key_row.add_suffix(&key_cap_group(&["Alt", "Space"]));
    let copy_l = gtk4::Button::from_icon_name("edit-copy-symbolic");
    copy_l.add_css_class("flat");
    copy_l.set_valign(gtk4::Align::Center);
    copy_l.set_tooltip_text(Some("Copy command: yank --launcher"));
    {
        let ctx_c = ctx.clone();
        let dlg = dialog.clone();
        copy_l.connect_clicked(move |_| {
            ctx_c.clipboard.copy_text("yank --launcher");
            dlg.add_toast(adw::Toast::new("Copied \"yank --launcher\""));
        });
    }
    yank_key_row.add_suffix(&copy_l);
    keys_group.add(&yank_key_row);

    let clip_key_row = adw::ActionRow::builder()
        .title("Clipboard key")
        .subtitle(&clipboard_sub)
        .build();
    clip_key_row.add_suffix(&key_cap_group(&["Ctrl", "Shift", "V"]));
    let copy_c = gtk4::Button::from_icon_name("edit-copy-symbolic");
    copy_c.add_css_class("flat");
    copy_c.set_valign(gtk4::Align::Center);
    copy_c.set_tooltip_text(Some("Copy command: yank --clipboard"));
    {
        let ctx_c = ctx.clone();
        let dlg = dialog.clone();
        copy_c.connect_clicked(move |_| {
            ctx_c.clipboard.copy_text("yank --clipboard");
            dlg.add_toast(adw::Toast::new("Copied \"yank --clipboard\""));
        });
    }
    clip_key_row.add_suffix(&copy_c);
    keys_group.add(&clip_key_row);
    page.add(&keys_group);

    let startup_group = adw::PreferencesGroup::new();
    let autostart = adw::SwitchRow::builder()
        .title("Start at login")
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
        .title("Show tray icon")
        .subtitle("Uses StatusNotifierItem when the desktop offers it")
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

    let look_group = adw::PreferencesGroup::new();
    let appearance_model = gtk4::StringList::new(&["System", "Light", "Dark"]);
    let appearance_row = adw::ComboRow::builder()
        .title("Appearance")
        .model(&appearance_model)
        .selected(ctx.settings.borrow().appearance.to_index())
        .build();
    {
        let ctx_s = ctx.clone();
        appearance_row.connect_selected_notify(move |row| {
            let mode = AppearanceMode::from_index(row.selected());
            ctx_s.update_settings(|s| s.appearance = mode);
        });
    }
    look_group.add(&appearance_row);

    let accent_row = adw::ActionRow::builder().title("Accent").build();
    let swatches = gtk4::Box::new(gtk4::Orientation::Horizontal, 6);
    swatches.set_valign(gtk4::Align::Center);
    let current_accent = ctx.settings.borrow().accent;
    for choice in AccentChoice::ALL {
        let btn = gtk4::Button::new();
        btn.add_css_class("yank-accent-swatch");
        btn.add_css_class(&format!(
            "yank-accent-{}",
            choice.name().to_ascii_lowercase()
        ));
        btn.set_tooltip_text(Some(choice.name()));
        if choice == current_accent {
            btn.add_css_class("active");
        }
        let ctx_a = ctx.clone();
        let swatches_ref = swatches.clone();
        btn.connect_clicked(move |clicked| {
            let mut child = swatches_ref.first_child();
            while let Some(w) = child {
                w.remove_css_class("active");
                child = w.next_sibling();
            }
            clicked.add_css_class("active");
            ctx_a.update_settings(|s| s.accent = choice);
        });
        swatches.append(&btn);
    }
    accent_row.add_suffix(&swatches);
    look_group.add(&accent_row);
    page.add(&look_group);

    page
}

fn build_clipboard_page(
    ctx: &AppContext,
    dialog: &adw::PreferencesDialog,
) -> adw::PreferencesPage {
    let page = adw::PreferencesPage::builder()
        .name(PreferencesPageId::Clipboard.name())
        .title(PreferencesPageId::Clipboard.title())
        .icon_name("edit-paste-symbolic")
        .build();

    let history_group = adw::PreferencesGroup::builder().title("History").build();

    let capture_row = adw::ActionRow::builder()
        .title("Background capture")
        .subtitle(ctx.clipboard.status_summary())
        .build();
    history_group.add(&capture_row);

    let retention_model = gtk4::StringList::new(&["7 days", "30 days", "90 days", "Forever"]);
    let retention_row = adw::ComboRow::builder()
        .title("Keep for")
        .model(&retention_model)
        .selected(ctx.settings.borrow().retention.to_index())
        .build();
    {
        let ctx_s = ctx.clone();
        retention_row.connect_selected_notify(move |row| {
            let retention = RetentionDays::from_index(row.selected());
            ctx_s.update_settings(|s| s.retention = retention);
            ctx_s.prune_expired_clips();
        });
    }
    history_group.add(&retention_row);

    let plain_row = adw::SwitchRow::builder()
        .title("Copy plain text by default")
        .active(ctx.settings.borrow().paste_plain_by_default)
        .build();
    {
        let ctx_s = ctx.clone();
        plain_row.connect_active_notify(move |row| {
            ctx_s.update_settings(|s| s.paste_plain_by_default = row.is_active());
        });
    }
    history_group.add(&plain_row);

    let short_row = adw::SwitchRow::builder()
        .title("Ignore single-character copies")
        .active(ctx.settings.borrow().ignore_short_copies)
        .build();
    {
        let ctx_s = ctx.clone();
        short_row.connect_active_notify(move |row| {
            ctx_s.update_settings(|s| s.ignore_short_copies = row.is_active());
        });
    }
    history_group.add(&short_row);

    let source_row = adw::SwitchRow::builder()
        .title("Remember source")
        .active(ctx.settings.borrow().remember_source)
        .build();
    {
        let ctx_s = ctx.clone();
        source_row.connect_active_notify(move |row| {
            ctx_s.update_settings(|s| s.remember_source = row.is_active());
        });
    }
    history_group.add(&source_row);
    page.add(&history_group);

    let privacy_group = adw::PreferencesGroup::builder().title("Privacy").build();
    let excluded = ctx.settings.borrow().excluded_apps.join(", ");
    let excluded_row = adw::EntryRow::builder()
        .title("Never keep copies from (comma-separated app IDs)")
        .text(&excluded)
        .build();
    {
        let ctx_e = ctx.clone();
        excluded_row.connect_changed(move |row| {
            let parsed: Vec<String> = row
                .text()
                .split(',')
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
            ctx_e.update_settings(|s| s.excluded_apps = parsed);
        });
    }
    privacy_group.add(&excluded_row);

    let clear_title = if ctx.has_active_sync() {
        "Clear clipboard history on all devices"
    } else {
        "Clear clipboard history"
    };
    let clear_row = adw::ButtonRow::builder().title(clear_title).build();
    clear_row.add_css_class("destructive-action");
    {
        let ctx_c = ctx.clone();
        let dlg = dialog.clone();
        clear_row.connect_activated(move |_| {
            let synced = ctx_c.has_active_sync();
            ctx_c.run_command(CommandId::ClearClipboardHistory);
            dlg.add_toast(adw::Toast::new(if synced {
                "Clipboard history cleared on all devices"
            } else {
                "Clipboard history cleared"
            }));
        });
    }
    privacy_group.add(&clear_row);
    page.add(&privacy_group);

    page
}

fn build_launcher_page(ctx: &AppContext) -> adw::PreferencesPage {
    let page = adw::PreferencesPage::builder()
        .name(PreferencesPageId::Launcher.name())
        .title(PreferencesPageId::Launcher.title())
        .icon_name("system-search-symbolic")
        .build();

    let sources_group = adw::PreferencesGroup::builder().title("Search").build();

    let apps_row = adw::SwitchRow::builder()
        .title("Applications")
        .active(ctx.settings.borrow().search_apps)
        .build();
    {
        let ctx_s = ctx.clone();
        apps_row.connect_active_notify(move |r| {
            ctx_s.update_settings(|s| s.search_apps = r.is_active());
        });
    }
    sources_group.add(&apps_row);

    let files_row = adw::SwitchRow::builder()
        .title("Files")
        .active(ctx.settings.borrow().search_files)
        .build();
    {
        let ctx_s = ctx.clone();
        files_row.connect_active_notify(move |r| {
            ctx_s.update_settings(|s| s.search_files = r.is_active());
        });
    }
    sources_group.add(&files_row);

    let clips_row = adw::SwitchRow::builder()
        .title("Clipboard history")
        .active(ctx.settings.borrow().search_clips)
        .build();
    {
        let ctx_s = ctx.clone();
        clips_row.connect_active_notify(move |r| {
            ctx_s.update_settings(|s| s.search_clips = r.is_active());
        });
    }
    sources_group.add(&clips_row);

    let snippets_row = adw::SwitchRow::builder()
        .title("Snippets")
        .active(ctx.settings.borrow().search_snippets)
        .build();
    {
        let ctx_s = ctx.clone();
        snippets_row.connect_active_notify(move |r| {
            ctx_s.update_settings(|s| s.search_snippets = r.is_active());
        });
    }
    sources_group.add(&snippets_row);
    page.add(&sources_group);

    let order_group = adw::PreferencesGroup::new();
    let sort_model = gtk4::StringList::new(&["Most used", "Recently used", "Name"]);
    let sort_row = adw::ComboRow::builder()
        .title("Sort applications by")
        .model(&sort_model)
        .selected(ctx.settings.borrow().app_sort.to_index())
        .build();
    {
        let ctx_s = ctx.clone();
        sort_row.connect_selected_notify(move |r| {
            ctx_s.update_settings(|s| s.app_sort = AppSortOrder::from_index(r.selected()));
        });
    }
    order_group.add(&sort_row);

    let web_entry = adw::EntryRow::builder()
        .title("Web search URL")
        .text(&ctx.settings.borrow().web_search_url)
        .build();
    {
        let ctx_s = ctx.clone();
        web_entry.connect_changed(move |r| {
            let val = r.text().to_string();
            ctx_s.update_settings(|s| s.web_search_url = val);
        });
    }
    order_group.add(&web_entry);
    page.add(&order_group);

    page
}

fn build_sync_page(ctx: &AppContext, dialog: &adw::PreferencesDialog) -> adw::PreferencesPage {
    let page = adw::PreferencesPage::builder()
        .name(PreferencesPageId::Sync.name())
        .title(PreferencesPageId::Sync.title())
        .icon_name("emblem-synchronizing-symbolic")
        .build();

    let server_group = adw::PreferencesGroup::builder().title("Sync").build();

    let mode_model = gtk4::StringList::new(&["Off", "Your server"]);
    let mode_row = adw::ComboRow::builder()
        .title("Route")
        .model(&mode_model)
        .selected(match ctx.settings.borrow().sync_mode {
            SyncMode::Off => 0,
            SyncMode::SelfHosted => 1,
        })
        .build();

    // Address edits stay local to the form until a connection succeeds.
    let addr_row = adw::EntryRow::builder()
        .title("Server address")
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

    let connect_group = adw::PreferencesGroup::builder().title("Connect").build();

    let enrol_row = adw::EntryRow::builder().title("Enrol token").build();
    let enrol_btn = gtk4::Button::with_label("Create account");
    enrol_btn.add_css_class("suggested-action");
    enrol_btn.add_css_class("yank-primary-btn");
    enrol_btn.set_valign(gtk4::Align::Center);
    {
        let ctx_e = ctx.clone();
        let enrol_entry = enrol_row.clone();
        let addr_entry = addr_row.clone();
        let dlg = dialog.clone();
        enrol_btn.connect_clicked(move |_| {
            let server = addr_entry.text().trim().to_string();
            let token = enrol_entry.text().trim().to_string();
            if server.is_empty() || token.is_empty() {
                dlg.add_toast(adw::Toast::new("Enter server address and enrol token"));
                return;
            }
            let dlg_res = dlg.clone();
            let ctx_cb = ctx_e.clone();
            ctx_e.enroll_account(server, token, move |res| match res {
                Ok((recovery_key, persistence)) => {
                    if let SyncPersistence::SessionOnly(reason) = persistence {
                        dlg_res.add_toast(adw::Toast::new(&format!(
                            "Session-only connection — keyring unavailable ({reason})"
                        )));
                    }
                    show_recovery_key_sheet(&dlg_res, &ctx_cb, &recovery_key);
                }
                Err(err) => {
                    dlg_res.add_toast(adw::Toast::new(&format!("Could not create account: {err}")));
                }
            });
        });
    }
    enrol_row.add_suffix(&enrol_btn);
    connect_group.add(&enrol_row);

    let recovery_row = adw::EntryRow::builder().title("Recovery key").build();
    let recovery_btn = gtk4::Button::with_label("Recover");
    recovery_btn.set_valign(gtk4::Align::Center);
    {
        let ctx_r = ctx.clone();
        let rec_entry = recovery_row.clone();
        let addr_entry = addr_row.clone();
        let dlg = dialog.clone();
        recovery_btn.connect_clicked(move |_| {
            let server = addr_entry.text().trim().to_string();
            let key = rec_entry.text().trim().to_string();
            if server.is_empty() || key.is_empty() {
                dlg.add_toast(adw::Toast::new("Enter server address and recovery key"));
                return;
            }
            let dlg_res = dlg.clone();
            ctx_r.join_with_recovery(server, key, move |res| match res {
                Ok(SyncPersistence::Durable) => {
                    dlg_res.add_toast(adw::Toast::new("Connected to sync server"));
                }
                Ok(SyncPersistence::SessionOnly(reason)) => {
                    dlg_res.add_toast(adw::Toast::new(&format!(
                        "Connected for this session only — keyring unavailable ({reason})"
                    )));
                }
                Err(err) => dlg_res.add_toast(adw::Toast::new(&format!("Recovery failed: {err}"))),
            });
        });
    }
    recovery_row.add_suffix(&recovery_btn);
    connect_group.add(&recovery_row);

    let pair_row = adw::EntryRow::builder().title("Pairing code").build();
    let pair_status_row = adw::ActionRow::builder()
        .title("Pairing confirmation")
        .use_markup(false)
        .visible(false)
        .build();
    let pair_btn = gtk4::Button::with_label("Pair");
    pair_btn.set_valign(gtk4::Align::Center);
    {
        let ctx_p = ctx.clone();
        let pair_entry = pair_row.clone();
        let addr_entry = addr_row.clone();
        let pair_stat = pair_status_row.clone();
        let dlg = dialog.clone();
        pair_btn.connect_clicked(move |_| {
            let server = addr_entry.text().trim().to_string();
            let code = pair_entry.text().trim().to_string();
            if server.is_empty() || code.is_empty() {
                dlg.add_toast(adw::Toast::new("Enter server address and pairing code"));
                return;
            }
            let dlg_conf = dlg.clone();
            let stat_conf = pair_stat.clone();
            let dlg_done = dlg.clone();
            let stat_done = pair_stat.clone();
            ctx_p.join_with_pairing_code(
                server,
                code,
                move |res| match res {
                    Ok(confirmation) => {
                        stat_conf.set_subtitle(&format!(
                            "Confirm on your other device: {confirmation}"
                        ));
                        stat_conf.set_visible(true);
                        dlg_conf.add_toast(adw::Toast::new(&format!(
                            "Confirm on your other device: {confirmation}"
                        )));
                    }
                    Err(err) => {
                        stat_conf.set_subtitle(&format!("Pairing failed: {err}"));
                        stat_conf.set_visible(true);
                        dlg_conf.add_toast(adw::Toast::new(&format!("Pairing failed: {err}")));
                    }
                },
                move |res| match res {
                    Ok(SyncPersistence::Durable) => {
                        stat_done.set_subtitle("Paired and syncing");
                        stat_done.set_visible(true);
                        dlg_done.add_toast(adw::Toast::new("Device paired and syncing"));
                    }
                    Ok(SyncPersistence::SessionOnly(reason)) => {
                        stat_done.set_subtitle(&format!(
                            "Paired for this session only — keyring unavailable ({reason})"
                        ));
                        stat_done.set_visible(true);
                        dlg_done.add_toast(adw::Toast::new(&format!(
                            "Paired for this session only — keyring unavailable ({reason})"
                        )));
                    }
                    Err(err) => {
                        stat_done.set_subtitle(&err);
                        stat_done.set_visible(true);
                        dlg_done.add_toast(adw::Toast::new(&err));
                    }
                },
            );
        });
    }
    pair_row.add_suffix(&pair_btn);
    connect_group.add(&pair_row);
    connect_group.add(&pair_status_row);
    page.add(&connect_group);

    let devices_group = adw::PreferencesGroup::builder().title("Devices").build();
    let stored_devices = ctx
        .active_sync_scope()
        .and_then(|scope| ctx.storage.borrow().list_devices(&scope).ok())
        .unwrap_or_default();
    if stored_devices.is_empty() {
        let this_dev = adw::ActionRow::builder()
            .title(&ctx.settings.borrow().device_name)
            .subtitle("This computer · Linux")
            .use_markup(false)
            .build();
        devices_group.add(&this_dev);
    } else {
        for dev in stored_devices {
            let row = adw::ActionRow::builder()
                .title(&dev.name)
                .subtitle(platform_label(&dev.platform))
                .use_markup(false)
                .build();
            devices_group.add(&row);
        }
    }

    let add_device_row = adw::ButtonRow::builder().title("Add device…").build();
    {
        let ctx_add = ctx.clone();
        let dlg = dialog.clone();
        add_device_row.connect_activated(move |_| match ctx_add.start_add_device_offer() {
            Ok(offer) => show_add_device_sheet(&dlg, &ctx_add, offer),
            Err(err) => dlg.add_toast(adw::Toast::new(&err)),
        });
    }
    devices_group.add(&add_device_row);

    let show_rec_row = adw::ButtonRow::builder().title("Recovery key…").build();
    {
        let ctx_rec = ctx.clone();
        let dlg = dialog.clone();
        show_rec_row.connect_activated(move |_| {
            if let Some(key) = ctx_rec.current_recovery_key() {
                show_recovery_key_sheet(&dlg, &ctx_rec, &key);
            } else {
                dlg.add_toast(adw::Toast::new("Connect to a sync server first"));
            }
        });
    }
    devices_group.add(&show_rec_row);
    page.add(&devices_group);

    // Keep the status row live while Preferences is open.
    {
        let status_weak = status_row.downgrade();
        let ctx_poll = ctx.clone();
        glib::timeout_add_local(Duration::from_millis(500), move || {
            let Some(row) = status_weak.upgrade() else {
                return glib::ControlFlow::Break;
            };
            let current = ctx_poll.sync_status_text();
            if row.subtitle().as_deref() != Some(current.as_str()) {
                row.set_subtitle(&current);
            }
            glib::ControlFlow::Continue
        });
    }

    let is_self_hosted = matches!(ctx.settings.borrow().sync_mode, SyncMode::SelfHosted);
    addr_row.set_visible(is_self_hosted);
    status_row.set_visible(is_self_hosted);
    headers_section.group.set_visible(is_self_hosted);
    connect_group.set_visible(is_self_hosted);
    devices_group.set_visible(is_self_hosted);
    if is_self_hosted {
        headers_section.load();
    }

    {
        let ctx_m = ctx.clone();
        let addr_r = addr_row;
        let status_r = status_row;
        let headers_s = headers_section;
        let conn_g = connect_group;
        let dev_g = devices_group;
        mode_row.connect_selected_notify(move |r| {
            let show = r.selected() == 1;
            addr_r.set_visible(show);
            status_r.set_visible(show);
            headers_s.group.set_visible(show);
            conn_g.set_visible(show);
            dev_g.set_visible(show);
            if show {
                headers_s.load();
            } else {
                ctx_m.disconnect_sync();
                headers_s.clear();
                status_r.set_subtitle("Off");
            }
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

fn show_recovery_key_sheet(
    parent: &adw::PreferencesDialog,
    ctx: &AppContext,
    recovery_key: &str,
) {
    let sheet = adw::Dialog::builder()
        .title("Save your recovery key")
        .content_width(480)
        .build();

    let bx = gtk4::Box::new(gtk4::Orientation::Vertical, 16);
    bx.set_margin_top(20);
    bx.set_margin_bottom(20);
    bx.set_margin_start(24);
    bx.set_margin_end(24);

    let header = adw::HeaderBar::new();
    header.set_show_end_title_buttons(false);
    header.set_show_start_title_buttons(false);

    let frame = gtk4::Frame::new(None);
    let key_lbl = gtk4::Label::new(Some(recovery_key));
    key_lbl.add_css_class("yank-code-mono");
    key_lbl.set_selectable(true);
    key_lbl.set_wrap(true);
    key_lbl.set_margin_top(16);
    key_lbl.set_margin_bottom(16);
    key_lbl.set_margin_start(16);
    key_lbl.set_margin_end(16);
    frame.set_child(Some(&key_lbl));
    bx.append(&frame);

    let actions = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
    let copy_btn = gtk4::Button::with_label("Copy");
    {
        let ctx_c = ctx.clone();
        let key_str = recovery_key.to_string();
        let parent_t = parent.clone();
        copy_btn.connect_clicked(move |_| {
            ctx_c.clipboard.copy_text(&key_str);
            parent_t.add_toast(adw::Toast::new("Recovery key copied"));
        });
    }
    actions.append(&copy_btn);

    let spacer = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
    spacer.set_hexpand(true);
    actions.append(&spacer);

    let done_btn = gtk4::Button::with_label("I saved it");
    done_btn.add_css_class("suggested-action");
    done_btn.add_css_class("yank-primary-btn");
    {
        let sheet_c = sheet.clone();
        done_btn.connect_clicked(move |_| {
            sheet_c.close();
        });
    }
    actions.append(&done_btn);
    bx.append(&actions);

    let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    wrapper.append(&header);
    wrapper.append(&bx);
    sheet.set_child(Some(&wrapper));
    sheet.present(Some(parent));
}

fn show_add_device_sheet(
    parent: &adw::PreferencesDialog,
    ctx: &AppContext,
    offer: crate::sync::crypto::PairingOffer,
) {
    let sheet = adw::Dialog::builder()
        .title("Add device")
        .content_width(380)
        .build();

    let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    let header = adw::HeaderBar::new();
    wrapper.append(&header);

    let bx = gtk4::Box::new(gtk4::Orientation::Vertical, 12);
    bx.set_margin_top(16);
    bx.set_margin_bottom(20);
    bx.set_margin_start(24);
    bx.set_margin_end(24);

    // Compact code without hyphens so Apple scanners accept the QR payload.
    let qr_payload = format!(
        "yank-pair:{}#{}",
        offer.server_address,
        offer.compact_pairing_code()
    );
    bx.append(&qr_code_widget(&qr_payload, 180));

    let code_lbl = gtk4::Label::new(Some(&offer.pairing_code));
    code_lbl.add_css_class("yank-code-mono");
    code_lbl.set_selectable(true);
    code_lbl.set_halign(gtk4::Align::Center);
    bx.append(&code_lbl);

    let confirm_entry = gtk4::Entry::builder()
        .placeholder_text("Confirmation code from new device")
        .build();
    bx.append(&confirm_entry);

    let state_lbl = gtk4::Label::new(None);
    state_lbl.add_css_class("yank-row-secondary");
    state_lbl.set_wrap(true);
    state_lbl.set_halign(gtk4::Align::Center);
    state_lbl.set_visible(false);
    bx.append(&state_lbl);

    let abort_slot: Rc<RefCell<Option<tokio::task::AbortHandle>>> = Rc::new(RefCell::new(None));
    {
        let abort_on_close = abort_slot.clone();
        sheet.connect_closed(move |_| {
            if let Some(handle) = abort_on_close.borrow_mut().take() {
                handle.abort();
            }
        });
    }

    let approve_btn = gtk4::Button::with_label("Approve device");
    approve_btn.add_css_class("suggested-action");
    approve_btn.add_css_class("yank-primary-btn");
    {
        let ctx_a = ctx.clone();
        let entry_c = confirm_entry;
        let sheet_c = sheet.clone();
        let parent_t = parent.clone();
        let state_l = state_lbl;
        let abort_ref = abort_slot;
        let btn_ref = approve_btn.clone();
        approve_btn.connect_clicked(move |_| {
            let typed = entry_c.text().trim().to_string();
            if typed.is_empty() {
                return;
            }
            if let Some(prev) = abort_ref.borrow_mut().take() {
                prev.abort();
            }
            btn_ref.set_sensitive(false);
            state_l.set_text("Checking confirmation…");
            state_l.set_visible(true);

            let offer_c = offer.clone();
            let sheet_done = sheet_c.clone();
            let parent_done = parent_t.clone();
            let state_cb = state_l.clone();
            let btn_cb = btn_ref.clone();
            let abort_done = abort_ref.clone();

            let handle = ctx_a.approve_add_device(offer_c, typed, move |progress| match progress {
                AddDeviceProgress::WaitingForDevice => {
                    state_cb.set_text("Approval sent — waiting for new device to finish joining…");
                    state_cb.set_visible(true);
                }
                AddDeviceProgress::NoMatchYet => {
                    let _ = abort_done.borrow_mut().take();
                    btn_cb.set_sensitive(true);
                    state_cb.set_text("No matching confirmation yet");
                    state_cb.set_visible(true);
                }
                AddDeviceProgress::Paired(dev) => {
                    let _ = abort_done.borrow_mut().take();
                    sheet_done.close();
                    parent_done.add_toast(adw::Toast::new(&format!(
                        "Device paired: {} ({})",
                        dev.name,
                        platform_label(&dev.platform)
                    )));
                }
                AddDeviceProgress::Failed(err) => {
                    let _ = abort_done.borrow_mut().take();
                    btn_cb.set_sensitive(true);
                    state_cb.set_text(&err);
                    state_cb.set_visible(true);
                    parent_done.add_toast(adw::Toast::new(&format!("Pairing failed: {err}")));
                }
            });
            *abort_ref.borrow_mut() = handle;
        });
    }
    bx.append(&approve_btn);

    wrapper.append(&bx);
    sheet.set_child(Some(&wrapper));
    sheet.present(Some(parent));
}

fn build_about_page(ctx: &AppContext, dialog: &adw::PreferencesDialog) -> adw::PreferencesPage {
    let page = adw::PreferencesPage::builder()
        .name(PreferencesPageId::About.name())
        .title(PreferencesPageId::About.title())
        .icon_name("help-about-symbolic")
        .build();

    let brand_group = adw::PreferencesGroup::new();
    let header = gtk4::Box::new(gtk4::Orientation::Vertical, 8);
    header.set_halign(gtk4::Align::Center);
    header.set_margin_top(12);
    header.set_margin_bottom(12);
    header.append(&app_icon_widget(64));
    header.append(&wordmark_widget());
    let ver = gtk4::Label::new(Some(&format!("Version {APP_VERSION} · Linux")));
    ver.add_css_class("yank-row-secondary");
    header.append(&ver);
    brand_group.add(&header);
    page.add(&brand_group);

    let details_group = adw::PreferencesGroup::new();
    let storage_row = adw::ActionRow::builder()
        .title("History database")
        .subtitle(data_dir().display().to_string())
        .build();
    details_group.add(&storage_row);

    let setup_row = adw::ButtonRow::builder().title("Set up keys").build();
    {
        let ctx_f = ctx.clone();
        let dlg = dialog.clone();
        setup_row.connect_activated(move |_| {
            dlg.close();
            ctx_f.run_command(CommandId::OpenFirstRun);
        });
    }
    details_group.add(&setup_row);
    page.add(&details_group);

    page
}

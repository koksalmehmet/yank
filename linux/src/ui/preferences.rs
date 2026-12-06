// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::app::{AddDeviceProgress, AppContext, SyncPersistence};
use crate::commands::{CommandId, PreferencesPageId};
use crate::config::{
    APP_VERSION, AccentChoice, AppSortOrder, AppearanceMode, HistoryLimit, RetentionDays, SyncMode,
    data_dir,
};
use crate::storage::now_millis;
use crate::sync::crypto::{PairingOffer, normalize_server_address};
use crate::sync::now_unix_seconds;
use crate::sync::secret_store::{
    CustomHeader, MAX_CUSTOM_HEADERS, StoredHeaders, validate_custom_header,
    validate_custom_headers,
};
use crate::ui::{
    app_icon_widget, format_countdown, format_grouped_code, hold_confirm_button, key_cap_group,
    qr_code_widget, trigger_tokens, wordmark_widget,
};
use gtk4::gdk;
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

const PRIVACY_POLICY_URL: &str = "https://github.com/koksalmehmet/yank/blob/main/PRIVACY.md";
const SUPPORT_URL: &str = "https://github.com/koksalmehmet/yank/issues/new";

pub fn present_preferences(
    parent: Option<&gtk4::Widget>,
    ctx: &AppContext,
    initial_page: Option<PreferencesPageId>,
) -> adw::PreferencesDialog {
    let dialog = adw::PreferencesDialog::new();
    dialog.set_title("Preferences");
    dialog.set_search_enabled(true);
    dialog.set_content_width(740);
    dialog.set_content_height(520);

    let general = build_general_page(ctx, &dialog);
    let clipboard = build_clipboard_page(ctx, &dialog);
    let launcher = build_launcher_page(ctx, &dialog);
    let sync = build_sync_page(ctx, &dialog);
    let about = build_about_page(&dialog);

    dialog.add(&general);
    dialog.add(&clipboard);
    dialog.add(&launcher);
    dialog.add(&sync);
    dialog.add(&about);

    if let Some(page_id) = initial_page {
        dialog.set_visible_page_name(page_id.name());
    }

    dialog.present(parent);
    dialog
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
        Some(trigger) => format!("Ready ({trigger})"),
        None => "Set in system keyboard shortcuts".to_string(),
    };
    let clipboard_sub = match portal_status.clipboard_trigger() {
        Some(trigger) => format!("Ready ({trigger})"),
        None => "Set in system keyboard shortcuts".to_string(),
    };

    let yank_key_row = adw::ActionRow::builder()
        .title("Yank key")
        .subtitle(&launcher_sub)
        .build();
    if let Some(trigger) = portal_status.launcher_trigger() {
        let tokens = trigger_tokens(trigger);
        if !tokens.is_empty() {
            yank_key_row.add_suffix(&key_cap_group(&tokens));
        }
    }
    let copy_l = gtk4::Button::from_icon_name("edit-copy-symbolic");
    copy_l.add_css_class("flat");
    copy_l.set_valign(gtk4::Align::Center);
    copy_l.set_tooltip_text(Some("Copy command: yank --launcher"));
    copy_l.update_property(&[gtk4::accessible::Property::Label("Copy launcher command")]);
    {
        let ctx_c = ctx.clone();
        let dlg = dialog.clone();
        copy_l.connect_clicked(move |_| {
            let msg = if ctx_c.clipboard.copy_text("yank --launcher") {
                "Copied"
            } else {
                "Could not copy command"
            };
            dlg.add_toast(adw::Toast::new(msg));
        });
    }
    yank_key_row.add_suffix(&copy_l);
    keys_group.add(&yank_key_row);

    let clip_key_row = adw::ActionRow::builder()
        .title("Clipboard key")
        .subtitle(&clipboard_sub)
        .build();
    if let Some(trigger) = portal_status.clipboard_trigger() {
        let tokens = trigger_tokens(trigger);
        if !tokens.is_empty() {
            clip_key_row.add_suffix(&key_cap_group(&tokens));
        }
    }
    let copy_c = gtk4::Button::from_icon_name("edit-copy-symbolic");
    copy_c.add_css_class("flat");
    copy_c.set_valign(gtk4::Align::Center);
    copy_c.set_tooltip_text(Some("Copy command: yank --clipboard"));
    copy_c.update_property(&[gtk4::accessible::Property::Label("Copy clipboard command")]);
    {
        let ctx_c = ctx.clone();
        let dlg = dialog.clone();
        copy_c.connect_clicked(move |_| {
            let msg = if ctx_c.clipboard.copy_text("yank --clipboard") {
                "Copied"
            } else {
                "Could not copy command"
            };
            dlg.add_toast(adw::Toast::new(msg));
        });
    }
    clip_key_row.add_suffix(&copy_c);
    keys_group.add(&clip_key_row);

    let setup_row = adw::ButtonRow::builder().title("Set up keys").build();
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
        .title("Show icon in the top bar")
        .subtitle("Takes effect next time Yank starts")
        .active(ctx.settings.borrow().show_tray_icon)
        .build();
    {
        let ctx_s = ctx.clone();
        let dlg = dialog.clone();
        tray_row.connect_active_notify(move |row| {
            ctx_s.update_settings(|s| s.show_tray_icon = row.is_active());
            dlg.add_toast(adw::Toast::new("Takes effect next time Yank starts"));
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
    let mut first_toggle: Option<gtk4::ToggleButton> = None;
    for choice in AccentChoice::ALL {
        let btn = gtk4::ToggleButton::new();
        if let Some(ref group_head) = first_toggle {
            btn.set_group(Some(group_head));
        } else {
            first_toggle = Some(btn.clone());
        }
        btn.add_css_class("yank-accent-swatch");
        btn.add_css_class(&format!(
            "yank-accent-{}",
            choice.name().to_ascii_lowercase()
        ));
        btn.set_tooltip_text(Some(choice.name()));
        btn.update_property(&[gtk4::accessible::Property::Label(choice.name())]);
        if choice == current_accent {
            btn.set_active(true);
        }
        let ctx_a = ctx.clone();
        btn.connect_toggled(move |toggled| {
            if toggled.is_active() {
                ctx_a.update_settings(|s| s.accent = choice);
            }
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

    let pause_row = adw::SwitchRow::builder()
        .title("Pause clipboard capture")
        .active(ctx.settings.borrow().capture_paused)
        .build();
    {
        let ctx_s = ctx.clone();
        pause_row.connect_active_notify(move |row| {
            ctx_s.update_settings(|s| s.capture_paused = row.is_active());
        });
    }
    history_group.add(&pause_row);

    let capture_row = adw::ActionRow::builder()
        .title("Background capture")
        .subtitle(ctx.clipboard.status_summary())
        .build();
    history_group.add(&capture_row);

    let initial_limit = ctx.settings.borrow().history_limit;
    let limit_model = if initial_limit == HistoryLimit::NoLimit {
        gtk4::StringList::new(&["100 clips", "500 clips", "1,000 clips", "No limit"])
    } else {
        gtk4::StringList::new(&["100 clips", "500 clips", "1,000 clips"])
    };
    let limit_row = adw::ComboRow::builder()
        .title("Keep up to")
        .model(&limit_model)
        .selected(initial_limit.to_index())
        .build();
    {
        let ctx_s = ctx.clone();
        let dlg = dialog.clone();
        let prev_limit = Rc::new(Cell::new(initial_limit));
        let suppress = Rc::new(Cell::new(false));
        limit_row.connect_selected_notify(move |row| {
            if suppress.get() {
                return;
            }
            let next = HistoryLimit::from_index(row.selected());
            let prev = prev_limit.get();
            if next == prev {
                return;
            }
            let lower = match (next.max_clips(), prev.max_clips()) {
                (Some(next_max), Some(prev_max)) => next_max < prev_max,
                (Some(_), None) => true,
                (None, _) => false,
            };
            let affected = if let Some(next_max) = next.max_clips().filter(|_| lower) {
                match ctx_s.storage.borrow().count_clips_exceeding_limit(next_max) {
                    Ok(count) => count,
                    Err(err) => {
                        eprintln!("yank: could not count clips exceeding history limit: {err}");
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
            };
            if affected == 0 {
                prev_limit.set(next);
                ctx_s.update_settings(|s| s.history_limit = next);
                ctx_s.apply_history_limit();
                return;
            }
            let noun = if affected == 1 { "clip" } else { "clips" };
            let scope = if ctx_s.has_active_sync() {
                "on this computer and your synced devices"
            } else {
                "on this computer"
            };
            let body = format!(
                "This permanently deletes {affected} {noun} {scope}."
            );
            let alert = adw::AlertDialog::new(Some("Lower history limit?"), Some(&body));
            alert.add_response("cancel", "Cancel");
            alert.add_response("confirm", "Delete clips");
            alert.set_response_appearance("confirm", adw::ResponseAppearance::Destructive);
            alert.set_default_response(Some("cancel"));
            alert.set_close_response("cancel");
            let ctx_c = ctx_s.clone();
            let row_c = row.clone();
            let prev_c = prev_limit.clone();
            let sup_c = suppress.clone();
            alert.connect_response(None, move |_dlg, response| {
                if response == "confirm" {
                    prev_c.set(next);
                    ctx_c.update_settings(|s| s.history_limit = next);
                    ctx_c.apply_history_limit();
                } else {
                    sup_c.set(true);
                    row_c.set_selected(prev.to_index());
                    sup_c.set(false);
                }
            });
            alert.present(Some(&dlg));
        });
    }
    history_group.add(&limit_row);

    let retention_model = gtk4::StringList::new(&["7 days", "30 days", "90 days", "Forever"]);
    let initial_retention = ctx.settings.borrow().retention;
    let retention_row = adw::ComboRow::builder()
        .title("Keep for")
        .model(&retention_model)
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
                ctx_s.update_settings(|s| s.retention = next);
                ctx_s.prune_expired_clips();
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
            let alert = adw::AlertDialog::new(Some("Shorten history retention?"), Some(&body));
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
                    ctx_c.update_settings(|s| s.retention = next);
                    ctx_c.prune_expired_clips();
                } else {
                    sup_c.set(true);
                    row_c.set_selected(prev.to_index());
                    sup_c.set(false);
                }
            });
            alert.present(Some(&dlg));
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

    let privacy_group = adw::PreferencesGroup::builder()
        .title("Privacy")
        .description("Separate app names with commas.")
        .build();
    let excluded = ctx.settings.borrow().excluded_apps.join(", ");
    let excluded_row = adw::EntryRow::builder()
        .title("Excluded apps")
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
            dlg.add_toast(adw::Toast::new("Excluded apps saved"));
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
            let dlg_toast = dlg.clone();
            ctx_c.confirm_clear_clipboard_history(
                Some(dlg.upcast_ref::<gtk4::Widget>()),
                Some(Rc::new(move |outcome| match outcome {
                    Ok(synced) => {
                        dlg_toast.add_toast(adw::Toast::new(if synced {
                            "Clipboard history cleared on all devices"
                        } else {
                            "Clipboard history cleared"
                        }));
                    }
                    Err(msg) => {
                        dlg_toast.add_toast(adw::Toast::new(&msg));
                    }
                })),
            );
        });
    }
    privacy_group.add(&clear_row);
    page.add(&privacy_group);

    page
}

fn build_launcher_page(
    ctx: &AppContext,
    dialog: &adw::PreferencesDialog,
) -> adw::PreferencesPage {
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

    let order_group = adw::PreferencesGroup::builder()
        .description("Use {query} or %s where the search text goes.")
        .build();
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
        .show_apply_button(true)
        .build();
    {
        let ctx_s = ctx.clone();
        let dlg = dialog.clone();
        web_entry.connect_apply(move |r| {
            let val = r.text().trim().to_string();
            let valid_scheme = val.starts_with("https://") || val.starts_with("http://");
            let has_placeholder = val.contains("{query}") || val.contains("%s");
            if !valid_scheme || !has_placeholder {
                dlg.add_toast(adw::Toast::new(
                    "Enter an http:// or https:// URL containing {query}",
                ));
                return;
            }
            ctx_s.update_settings(|s| s.web_search_url = val.clone());
            if r.text().as_str() != val {
                r.set_text(&val);
            }
            dlg.add_toast(adw::Toast::new("Web search URL saved"));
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

    let method_model = gtk4::StringList::new(&["New account", "Join with a code", "Use recovery key"]);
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
    let submit_row = adw::ActionRow::builder().title("Account").build();
    submit_row.add_suffix(&submit_btn);
    connect_group.add(&submit_row);
    page.add(&connect_group);

    let devices_group = adw::PreferencesGroup::builder().title("Devices").build();
    let device_rows: Rc<RefCell<Vec<adw::ActionRow>>> = Rc::new(RefCell::new(Vec::new()));
    let device_snapshot_key: Rc<RefCell<String>> = Rc::new(RefCell::new(String::new()));

    let add_device_row = adw::ButtonRow::builder().title("Add device…").build();
    devices_group.add(&add_device_row);
    page.add(&devices_group);

    let rebuild_devices: Rc<dyn Fn()> = {
        let ctx_d = ctx.clone();
        let group = devices_group.clone();
        let rows_slot = device_rows.clone();
        let key_slot = device_snapshot_key.clone();
        let add_row = add_device_row.clone();
        Rc::new(move || {
            let stored = ctx_d
                .active_sync_scope()
                .and_then(|scope| ctx_d.storage.borrow().list_devices(&scope).ok())
                .unwrap_or_default();
            let snapshot_key = if stored.is_empty() {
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

            if stored.is_empty() {
                let this_dev = adw::ActionRow::builder()
                    .title(&ctx_d.settings.borrow().device_name)
                    .subtitle("This computer · Linux")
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
        add_device_row.connect_activated(move |_| match ctx_add.start_add_device_offer() {
            Ok(offer) => show_add_device_sheet(&dlg, &ctx_add, offer, refresh_devs.clone()),
            Err(err) => dlg.add_toast(adw::Toast::new(&err)),
        });
    }

    let apply_method_fields: Rc<dyn Fn(u32)> = {
        let enrol_r = enrol_row.clone();
        let pair_r = pair_row.clone();
        let rec_r = recovery_row.clone();
        let submit_b = submit_btn.clone();
        let err_r = connect_error_row.clone();
        let confirm_r = pair_confirm_row.clone();
        Rc::new(move |idx| {
            enrol_r.set_visible(idx == 0);
            pair_r.set_visible(idx == 1);
            rec_r.set_visible(idx == 2);
            err_r.set_visible(false);
            if idx != 1 {
                confirm_r.set_visible(false);
            }
            submit_b.set_label(match idx {
                1 => "Join",
                2 => "Use recovery key",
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
        Rc::new(move |self_hosted: bool| {
            let connected = self_hosted && ctx_v.has_active_sync();
            addr_r.set_visible(self_hosted);
            addr_r.set_editable(!connected);
            web_r.set_visible(connected);
            status_r.set_visible(connected);
            headers_s.group.set_visible(self_hosted);
            conn_g.set_visible(self_hosted && !connected);
            dev_g.set_visible(connected);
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
        let err_r = connect_error_row.clone();
        let confirm_r = pair_confirm_row.clone();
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
                    let btn_c = btn.clone();
                    let busy_c = busy.clone();
                    let err_c = err_r.clone();
                    let dlg_res = dlg.clone();
                    let ctx_cb = ctx_sub.clone();
                    let vis_c = apply_vis.clone();
                    ctx_sub.enroll_account(server, token, move |res| {
                        busy_c.set(false);
                        btn_c.set_sensitive(true);
                        btn_c.set_label("Create account");
                        match res {
                            Ok((recovery_key, persistence)) => {
                                vis_c(true);
                                if let SyncPersistence::SessionOnly(reason) = persistence {
                                    dlg_res.add_toast(adw::Toast::new(&format!(
                                        "Session-only connection — keyring unavailable ({reason})"
                                    )));
                                }
                                show_recovery_key_sheet(&dlg_res, &ctx_cb, &recovery_key);
                            }
                            Err(err) => {
                                err_c.set_subtitle(&err);
                                err_c.set_visible(true);
                            }
                        }
                    });
                }
                1 => {
                    let code = pair_r.text().trim().to_string();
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
                            Ok((confirmation, expires)) => {
                                *code_slot.borrow_mut() = confirmation.clone();
                                let (_, countdown) = format_countdown(expires, now_unix_seconds());
                                stat_conf.set_subtitle(&format!(
                                    "{confirmation} · expires in {countdown}"
                                ));
                                stat_conf.set_visible(true);
                                if let Some(prev) = timer_slot.borrow_mut().take() {
                                    prev.remove();
                                }
                                let stat_tick = stat_conf.downgrade();
                                let timer_tick = timer_slot.clone();
                                let conf_text = confirmation;
                                let src = glib::timeout_add_local(Duration::from_secs(1), move || {
                                    let Some(row) = stat_tick.upgrade() else {
                                        let _ = timer_tick.borrow_mut().take();
                                        return glib::ControlFlow::Break;
                                    };
                                    let (rem, formatted) =
                                        format_countdown(expires, now_unix_seconds());
                                    if rem == 0 {
                                        let _ = timer_tick.borrow_mut().take();
                                        row.set_subtitle(&format!("{conf_text} · expired"));
                                        glib::ControlFlow::Break
                                    } else {
                                        row.set_subtitle(&format!(
                                            "{conf_text} · expires in {formatted}"
                                        ));
                                        glib::ControlFlow::Continue
                                    }
                                });
                                *timer_slot.borrow_mut() = Some(src);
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
        "Yank shows this key once. Anyone with the key can read your synced clips.",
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
        "I saved it",
        Rc::new({
            let sheet_c = sheet.clone();
            move || {
                sheet_c.set_can_close(true);
                sheet_c.close();
            }
        }),
    );
    actions.append(&hold_btn);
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

    let qr_slot = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    qr_slot.set_halign(gtk4::Align::Center);
    bx.append(&qr_slot);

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
    bx.append(&code_row);

    let expiry_lbl = gtk4::Label::new(None);
    expiry_lbl.add_css_class("yank-row-secondary");
    expiry_lbl.set_halign(gtk4::Align::Center);
    bx.append(&expiry_lbl);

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

    let approve_btn = gtk4::Button::with_label("Approve device");
    approve_btn.add_css_class("suggested-action");
    approve_btn.add_css_class("yank-primary-btn");
    bx.append(&approve_btn);

    let new_code_btn = gtk4::Button::with_label("New code");
    new_code_btn.set_visible(false);
    bx.append(&new_code_btn);

    let load_offer: Rc<dyn Fn(PairingOffer)> = {
        let offer_slot = current_offer.clone();
        let qr_box = qr_slot.clone();
        let code_l = code_lbl.clone();
        let code_r = code_row.clone();
        let exp_l = expiry_lbl.clone();
        let entry_c = confirm_entry.clone();
        let app_b = approve_btn.clone();
        let new_b = new_code_btn.clone();
        let stat_l = state_lbl.clone();
        let timers = timer_slot.clone();
        Rc::new(move |offer: PairingOffer| {
            let qr_payload = format!(
                "yank-pair:{}#{}",
                offer.server_address,
                offer.compact_pairing_code()
            );
            let expires = offer.expires;
            while let Some(child) = qr_box.first_child() {
                qr_box.remove(&child);
            }
            qr_box.append(&qr_code_widget(&qr_payload, 180));
            qr_box.set_visible(true);
            code_l.set_text(&offer.pairing_code);
            code_r.set_visible(true);
            entry_c.set_text("");
            entry_c.set_visible(true);
            app_b.set_visible(true);
            app_b.set_sensitive(true);
            new_b.set_visible(false);
            stat_l.set_visible(false);
            *offer_slot.borrow_mut() = offer;

            let (rem, formatted) = format_countdown(expires, now_unix_seconds());
            exp_l.set_text(&if rem == 0 {
                "Expired".to_string()
            } else {
                format!("Expires in {formatted}")
            });

            if let Some(prev) = timers.borrow_mut().take() {
                prev.remove();
            }
            let exp_w = exp_l.downgrade();
            let qr_w = qr_box.downgrade();
            let code_w = code_r.downgrade();
            let entry_w = entry_c.downgrade();
            let app_w = app_b.downgrade();
            let new_w = new_b.downgrade();
            let timer_tick = timers.clone();
            let src = glib::timeout_add_local(Duration::from_secs(1), move || {
                let Some(lbl) = exp_w.upgrade() else {
                    let _ = timer_tick.borrow_mut().take();
                    return glib::ControlFlow::Break;
                };
                let (rem, formatted) = format_countdown(expires, now_unix_seconds());
                if rem == 0 {
                    let _ = timer_tick.borrow_mut().take();
                    lbl.set_text("Expired");
                    if let Some(w) = qr_w.upgrade() {
                        w.set_visible(false);
                    }
                    if let Some(w) = code_w.upgrade() {
                        w.set_visible(false);
                    }
                    if let Some(w) = entry_w.upgrade() {
                        w.set_visible(false);
                    }
                    if let Some(w) = app_w.upgrade() {
                        w.set_visible(false);
                    }
                    if let Some(w) = new_w.upgrade() {
                        w.set_visible(true);
                    }
                    glib::ControlFlow::Break
                } else {
                    lbl.set_text(&format!("Expires in {formatted}"));
                    glib::ControlFlow::Continue
                }
            });
            *timers.borrow_mut() = Some(src);
        })
    };

    let first_offer = current_offer.borrow().clone();
    load_offer(first_offer);

    {
        let ctx_n = ctx.clone();
        let load_n = load_offer.clone();
        let state_n = state_lbl.clone();
        new_code_btn.connect_clicked(move |_| match ctx_n.start_add_device_offer() {
            Ok(fresh) => load_n(fresh),
            Err(err) => {
                state_n.set_text(&err);
                state_n.set_visible(true);
            }
        });
    }

    {
        let abort_on_close = abort_slot.clone();
        let timer_on_close = timer_slot.clone();
        sheet.connect_closed(move |_| {
            if let Some(handle) = abort_on_close.borrow_mut().take() {
                handle.abort();
            }
            if let Some(src) = timer_on_close.borrow_mut().take() {
                src.remove();
            }
        });
    }

    {
        let ctx_a = ctx.clone();
        let offer_ref = current_offer;
        let entry_c = confirm_entry;
        let sheet_c = sheet.clone();
        let parent_t = parent.clone();
        let state_l = state_lbl;
        let abort_ref = abort_slot;
        let btn_ref = approve_btn.clone();
        let paired_cb = on_paired;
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

            let offer_c = offer_ref.borrow().clone();
            let sheet_done = sheet_c.clone();
            let parent_done = parent_t.clone();
            let state_cb = state_l.clone();
            let btn_cb = btn_ref.clone();
            let abort_done = abort_ref.clone();
            let on_paired_cb = paired_cb.clone();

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
                    btn_cb.set_sensitive(true);
                    state_cb.set_text(&err);
                    state_cb.set_visible(true);
                    parent_done.add_toast(adw::Toast::new(&format!("Pairing failed: {err}")));
                }
            });
            *abort_ref.borrow_mut() = handle;
        });
    }

    wrapper.append(&bx);
    sheet.set_child(Some(&wrapper));
    sheet.present(Some(parent));
}

fn build_about_page(dialog: &adw::PreferencesDialog) -> adw::PreferencesPage {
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
    page.add(&details_group);

    let links_group = adw::PreferencesGroup::builder().title("Links").build();
    links_group.add(&external_link_row(
        "Privacy policy",
        PRIVACY_POLICY_URL,
        dialog,
    ));
    links_group.add(&external_link_row("Support", SUPPORT_URL, dialog));
    page.add(&links_group);

    page
}

fn external_link_row(
    title: &str,
    url: &'static str,
    dialog: &adw::PreferencesDialog,
) -> adw::ActionRow {
    let row = adw::ActionRow::builder()
        .title(title)
        .activatable(true)
        .build();
    let icon = gtk4::Image::from_icon_name("adw-external-link-symbolic");
    row.add_suffix(&icon);
    let dlg = dialog.clone();
    row.connect_activated(move |_| {
        if let Err(err) =
            gtk4::gio::AppInfo::launch_default_for_uri(url, gtk4::gio::AppLaunchContext::NONE)
        {
            dlg.add_toast(adw::Toast::new(&format!("Could not open link: {err}")));
        }
    });
    row
}

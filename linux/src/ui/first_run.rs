// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::app::AppContext;
use crate::portal::PortalShortcutsStatus;
use crate::ui::{animated_tick_widget, app_icon_widget, set_trigger_caps, wordmark_widget};
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::rc::Rc;

const FIRST_RUN_WIDTH: i32 = 520;
const FIRST_RUN_HEIGHT: i32 = 430;

#[derive(Clone)]
pub struct FirstRunWindow {
    window: adw::ApplicationWindow,
    toast_overlay: adw::ToastOverlay,
    clipboard_row: adw::ActionRow,
    clipboard_caps: gtk4::Box,
    bind_btn: gtk4::Button,
    manual_clipboard_row: adw::ActionRow,
    manual_launcher_row: adw::ActionRow,
    launcher_caps: gtk4::Box,
    clipboard_tick: Rc<dyn Fn()>,
    launcher_tick: Rc<dyn Fn()>,
    ctx: AppContext,
}

impl FirstRunWindow {
    pub fn new(app: &adw::Application, ctx: AppContext) -> Self {
        let window = adw::ApplicationWindow::builder()
            .application(app)
            .title("Yank")
            .default_width(FIRST_RUN_WIDTH)
            .default_height(FIRST_RUN_HEIGHT)
            .resizable(false)
            .hide_on_close(true)
            .build();

        let toast_overlay = adw::ToastOverlay::new();
        let root = gtk4::Box::new(gtk4::Orientation::Vertical, 0);

        let header = adw::HeaderBar::new();
        header.set_show_title(false);
        root.append(&header);

        let content = gtk4::Box::new(gtk4::Orientation::Vertical, 20);
        content.set_margin_top(12);
        content.set_margin_bottom(24);
        content.set_margin_start(32);
        content.set_margin_end(32);
        content.set_vexpand(true);

        let brand = gtk4::Box::new(gtk4::Orientation::Vertical, 12);
        brand.set_halign(gtk4::Align::Center);
        brand.append(&app_icon_widget(64));
        brand.append(&wordmark_widget());
        content.append(&brand);

        let list = gtk4::ListBox::new();
        list.add_css_class("boxed-list");
        list.set_selection_mode(gtk4::SelectionMode::None);

        let (clipboard_tick_widget, clipboard_tick) = animated_tick_widget(20);
        let clipboard_row = adw::ActionRow::builder()
            .title("Clipboard key")
            .subtitle("Opens your clipboard history")
            .build();
        let clipboard_suffix = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        clipboard_suffix.set_valign(gtk4::Align::Center);
        let clipboard_caps = gtk4::Box::new(gtk4::Orientation::Horizontal, 3);
        clipboard_caps.set_valign(gtk4::Align::Center);
        clipboard_caps.set_visible(false);
        clipboard_suffix.append(&clipboard_caps);
        let bind_btn = gtk4::Button::with_label("Bind clipboard key");
        bind_btn.set_valign(gtk4::Align::Center);
        {
            let ctx_b = ctx.clone();
            let row_b = clipboard_row.clone();
            bind_btn.connect_clicked(move |_| {
                row_b.set_subtitle("Waiting for system shortcut confirmation…");
                ctx_b.request_portal_shortcuts();
            });
        }
        clipboard_suffix.append(&bind_btn);
        clipboard_suffix.append(&clipboard_tick_widget);
        clipboard_row.add_suffix(&clipboard_suffix);
        list.append(&clipboard_row);

        let manual_expander = adw::ExpanderRow::builder()
            .title("Set it up myself")
            .subtitle("Copy commands for system keyboard settings")
            .build();

        let manual_clipboard_row = adw::ActionRow::builder()
            .title("Clipboard command")
            .subtitle("yank --clipboard")
            .build();
        let copy_clip_btn = gtk4::Button::with_label("Copy");
        copy_clip_btn.set_valign(gtk4::Align::Center);
        {
            let ctx_copy = ctx.clone();
            let toast_ov = toast_overlay.clone();
            let tick = clipboard_tick.clone();
            copy_clip_btn.connect_clicked(move |_| {
                if ctx_copy.clipboard.copy_text("yank --clipboard") {
                    tick();
                    toast_ov.add_toast(adw::Toast::new("Copied"));
                } else {
                    toast_ov.add_toast(adw::Toast::new("Could not copy command"));
                }
            });
        }
        manual_clipboard_row.add_suffix(&copy_clip_btn);
        manual_expander.add_row(&manual_clipboard_row);

        let (launcher_tick_widget, launcher_tick) = animated_tick_widget(20);
        let manual_launcher_row = adw::ActionRow::builder()
            .title("Launcher command")
            .subtitle("yank --launcher")
            .build();
        let launcher_suffix = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        launcher_suffix.set_valign(gtk4::Align::Center);
        let launcher_caps = gtk4::Box::new(gtk4::Orientation::Horizontal, 3);
        launcher_caps.set_valign(gtk4::Align::Center);
        launcher_caps.set_visible(false);
        launcher_suffix.append(&launcher_caps);
        let copy_launcher_btn = gtk4::Button::with_label("Copy");
        copy_launcher_btn.set_valign(gtk4::Align::Center);
        {
            let ctx_copy = ctx.clone();
            let toast_ov = toast_overlay.clone();
            let tick = launcher_tick.clone();
            copy_launcher_btn.connect_clicked(move |_| {
                if ctx_copy.clipboard.copy_text("yank --launcher") {
                    tick();
                    toast_ov.add_toast(adw::Toast::new("Copied"));
                } else {
                    toast_ov.add_toast(adw::Toast::new("Could not copy command"));
                }
            });
        }
        launcher_suffix.append(&copy_launcher_btn);
        launcher_suffix.append(&launcher_tick_widget);
        manual_launcher_row.add_suffix(&launcher_suffix);
        manual_expander.add_row(&manual_launcher_row);

        list.append(&manual_expander);
        content.append(&list);

        let footer = gtk4::Box::new(gtk4::Orientation::Horizontal, 12);
        footer.set_vexpand(true);
        footer.set_valign(gtk4::Align::End);

        let spacer = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
        spacer.set_hexpand(true);
        footer.append(&spacer);

        let start_btn = gtk4::Button::with_label("Start");
        start_btn.add_css_class("suggested-action");
        start_btn.add_css_class("pill");
        start_btn.add_css_class("yank-primary-btn");
        start_btn.set_width_request(110);
        {
            let ctx_start = ctx.clone();
            let win_start = window.clone();
            start_btn.connect_clicked(move |_| {
                ctx_start.complete_first_run();
                win_start.set_visible(false);
                ctx_start.show_clipboard();
            });
        }
        footer.append(&start_btn);
        content.append(&footer);

        root.append(&content);
        toast_overlay.set_child(Some(&root));
        window.set_content(Some(&toast_overlay));

        Self {
            window,
            toast_overlay,
            clipboard_row,
            clipboard_caps,
            bind_btn,
            manual_clipboard_row,
            manual_launcher_row,
            launcher_caps,
            clipboard_tick,
            launcher_tick,
            ctx,
        }
    }

    pub fn show(&self) {
        self.apply_portal_status(&self.ctx.portal_status.borrow());
        self.window.present();
    }

    pub fn apply_portal_status(&self, status: &PortalShortcutsStatus) {
        match status {
            PortalShortcutsStatus::Ready {
                clipboard_trigger,
                launcher_trigger,
            } => {
                set_trigger_caps(&self.clipboard_caps, clipboard_trigger.as_deref());
                if let Some(trigger) = clipboard_trigger {
                    self.clipboard_row.set_subtitle(&format!("Ready ({trigger})"));
                    self.bind_btn.set_visible(false);
                    (self.clipboard_tick)();
                } else {
                    self.clipboard_row
                        .set_subtitle("Set in system keyboard shortcuts");
                    self.bind_btn.set_visible(true);
                }
                set_trigger_caps(&self.launcher_caps, launcher_trigger.as_deref());
                if let Some(trigger) = launcher_trigger {
                    self.manual_launcher_row
                        .set_subtitle(&format!("Ready ({trigger})"));
                    (self.launcher_tick)();
                } else {
                    self.manual_launcher_row.set_subtitle("yank --launcher");
                }
            }
            PortalShortcutsStatus::Unavailable => {
                set_trigger_caps(&self.clipboard_caps, None);
                set_trigger_caps(&self.launcher_caps, None);
                self.clipboard_row
                    .set_subtitle("Set in system keyboard shortcuts");
                self.bind_btn.set_visible(false);
                self.manual_clipboard_row.set_subtitle("yank --clipboard");
                self.manual_launcher_row.set_subtitle("yank --launcher");
            }
            PortalShortcutsStatus::Checking => {
                set_trigger_caps(&self.clipboard_caps, None);
                set_trigger_caps(&self.launcher_caps, None);
                self.clipboard_row
                    .set_subtitle("Opens your clipboard history");
                self.bind_btn.set_visible(true);
            }
        }
    }

    pub fn show_toast(&self, msg: &str) {
        self.toast_overlay.add_toast(adw::Toast::new(msg));
    }
}

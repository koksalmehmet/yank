// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::app::AppContext;
use crate::portal::PortalShortcutsStatus;
use crate::ui::{animated_tick_widget, app_icon_widget, key_cap_group, wordmark_widget};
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
    launcher_row: adw::ActionRow,
    clipboard_row: adw::ActionRow,
    launcher_tick: Rc<dyn Fn()>,
    clipboard_tick: Rc<dyn Fn()>,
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

        let (launcher_tick_widget, launcher_tick) = animated_tick_widget(20);
        let launcher_row = adw::ActionRow::builder()
            .title("Yank key")
            .subtitle("Bind yank --launcher in desktop keyboard settings")
            .build();
        let launcher_suffix = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        launcher_suffix.set_valign(gtk4::Align::Center);
        launcher_suffix.append(&key_cap_group(&["Alt", "Space"]));
        let copy_launcher_btn = gtk4::Button::with_label("Copy");
        copy_launcher_btn.set_valign(gtk4::Align::Center);
        copy_launcher_btn.set_tooltip_text(Some("Copy command: yank --launcher"));
        {
            let ctx_copy = ctx.clone();
            let toast_ov = toast_overlay.clone();
            let tick = launcher_tick.clone();
            copy_launcher_btn.connect_clicked(move |_| {
                ctx_copy.clipboard.copy_text("yank --launcher");
                tick();
                toast_ov.add_toast(adw::Toast::new("Copied \"yank --launcher\""));
            });
        }
        launcher_suffix.append(&copy_launcher_btn);
        launcher_suffix.append(&launcher_tick_widget);
        launcher_row.add_suffix(&launcher_suffix);
        list.append(&launcher_row);

        let (clipboard_tick_widget, clipboard_tick) = animated_tick_widget(20);
        let clipboard_row = adw::ActionRow::builder()
            .title("Clipboard key")
            .subtitle("Bind yank --clipboard in desktop keyboard settings")
            .build();
        let clipboard_suffix = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        clipboard_suffix.set_valign(gtk4::Align::Center);
        clipboard_suffix.append(&key_cap_group(&["Ctrl", "Shift", "V"]));
        let copy_clip_btn = gtk4::Button::with_label("Copy");
        copy_clip_btn.set_valign(gtk4::Align::Center);
        copy_clip_btn.set_tooltip_text(Some("Copy command: yank --clipboard"));
        {
            let ctx_copy = ctx.clone();
            let toast_ov = toast_overlay.clone();
            let tick = clipboard_tick.clone();
            copy_clip_btn.connect_clicked(move |_| {
                ctx_copy.clipboard.copy_text("yank --clipboard");
                tick();
                toast_ov.add_toast(adw::Toast::new("Copied \"yank --clipboard\""));
            });
        }
        clipboard_suffix.append(&copy_clip_btn);
        clipboard_suffix.append(&clipboard_tick_widget);
        clipboard_row.add_suffix(&clipboard_suffix);
        list.append(&clipboard_row);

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
            let tick_l = launcher_tick.clone();
            let tick_c = clipboard_tick.clone();
            start_btn.connect_clicked(move |_| {
                tick_l();
                tick_c();
                ctx_start.complete_first_run();
                win_start.set_visible(false);
                ctx_start.show_launcher();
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
            launcher_row,
            clipboard_row,
            launcher_tick,
            clipboard_tick,
            ctx,
        }
    }

    pub fn show(&self) {
        self.apply_portal_status(&self.ctx.portal_status.borrow());
        self.window.present();
    }

    pub fn apply_portal_status(&self, status: &PortalShortcutsStatus) {
        if let Some(trigger) = status.launcher_trigger() {
            self.launcher_row
                .set_subtitle(&format!("Managed by desktop portal ({trigger})"));
            (self.launcher_tick)();
        } else {
            self.launcher_row
                .set_subtitle("Bind yank --launcher in desktop keyboard settings");
        }
        if let Some(trigger) = status.clipboard_trigger() {
            self.clipboard_row
                .set_subtitle(&format!("Managed by desktop portal ({trigger})"));
            (self.clipboard_tick)();
        } else {
            self.clipboard_row
                .set_subtitle("Bind yank --clipboard in desktop keyboard settings");
        }
    }

    pub fn show_toast(&self, msg: &str) {
        self.toast_overlay.add_toast(adw::Toast::new(msg));
    }
}

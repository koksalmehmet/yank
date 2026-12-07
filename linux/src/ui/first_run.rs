// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::app::AppContext;
use crate::portal::PortalShortcutsStatus;
use crate::ui::set_trigger_caps;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;

const FIRST_RUN_WIDTH: i32 = 520;
const FIRST_RUN_HEIGHT: i32 = 400;
const PANEL_COMMAND: &str = "yank --panel";
const TRY_IT_LINE: &str = "Lunch at 12:30 by the canal?";
const KEY_NOT_BOUND: &str = "Set it in your system keyboard shortcuts";
const PASTE_HELPER_MISSING: &str = "Install wtype (Wayland) or xdotool (X11)";

#[derive(Clone)]
pub struct FirstRunWindow {
    window: adw::ApplicationWindow,
    toast_overlay: adw::ToastOverlay,
    key_row: adw::ActionRow,
    key_caps: gtk4::Box,
    copy_command_btn: gtk4::Button,
    paste_row: adw::ActionRow,
    paste_state: gtk4::Label,
    try_it: gtk4::Label,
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

        let list = gtk4::ListBox::new();
        list.add_css_class("boxed-list");
        list.set_selection_mode(gtk4::SelectionMode::None);

        let key_row = adw::ActionRow::builder().title("Yank opens with").build();
        let key_suffix = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        key_suffix.set_valign(gtk4::Align::Center);
        let key_caps = gtk4::Box::new(gtk4::Orientation::Horizontal, 3);
        key_caps.set_valign(gtk4::Align::Center);
        key_caps.set_visible(false);
        key_suffix.append(&key_caps);
        let copy_command_btn = gtk4::Button::with_label("Copy command");
        copy_command_btn.set_valign(gtk4::Align::Center);
        copy_command_btn.set_visible(false);
        {
            let ctx_copy = ctx.clone();
            let toast_ov = toast_overlay.clone();
            copy_command_btn.connect_clicked(move |_| {
                let msg = if ctx_copy.clipboard.copy_text(PANEL_COMMAND) {
                    "Copied"
                } else {
                    "Could not copy the command"
                };
                toast_ov.add_toast(adw::Toast::new(msg));
            });
        }
        key_suffix.append(&copy_command_btn);
        let change_btn = gtk4::Button::with_label("Change key…");
        change_btn.set_valign(gtk4::Align::Center);
        {
            let ctx_b = ctx.clone();
            let row_b = key_row.clone();
            change_btn.connect_clicked(move |_| {
                row_b.set_subtitle("Waiting for the system to confirm");
                ctx_b.request_portal_shortcuts();
            });
        }
        key_suffix.append(&change_btn);
        key_row.add_suffix(&key_suffix);
        list.append(&key_row);

        let paste_row = adw::ActionRow::builder()
            .title("Paste into the app you were in")
            .build();
        let paste_state = gtk4::Label::new(None);
        paste_state.set_valign(gtk4::Align::Center);
        paste_row.add_suffix(&paste_state);
        list.append(&paste_row);
        content.append(&list);

        let try_it = gtk4::Label::new(None);
        try_it.set_xalign(0.0);
        try_it.set_wrap(true);
        content.append(&try_it);

        let sample = gtk4::Label::new(Some(TRY_IT_LINE));
        sample.set_selectable(true);
        sample.set_xalign(0.0);
        sample.set_margin_top(8);
        sample.set_margin_bottom(8);
        sample.set_margin_start(12);
        sample.set_margin_end(12);
        let sample_frame = gtk4::Frame::new(None);
        sample_frame.set_child(Some(&sample));
        content.append(&sample_frame);

        let footer = gtk4::Box::new(gtk4::Orientation::Horizontal, 12);
        footer.set_vexpand(true);
        footer.set_valign(gtk4::Align::End);

        let spacer = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
        spacer.set_hexpand(true);
        footer.append(&spacer);

        let done_btn = gtk4::Button::with_label("Done");
        done_btn.add_css_class("suggested-action");
        done_btn.add_css_class("pill");
        done_btn.add_css_class("yank-primary-btn");
        done_btn.set_width_request(110);
        {
            let ctx_done = ctx.clone();
            let win_done = window.clone();
            done_btn.connect_clicked(move |_| {
                ctx_done.complete_first_run();
                win_done.set_visible(false);
            });
        }
        footer.append(&done_btn);
        content.append(&footer);

        root.append(&content);
        toast_overlay.set_child(Some(&root));
        window.set_content(Some(&toast_overlay));

        Self {
            window,
            toast_overlay,
            key_row,
            key_caps,
            copy_command_btn,
            paste_row,
            paste_state,
            try_it,
            ctx,
        }
    }

    pub fn show(&self) {
        self.apply_portal_status(&self.ctx.portal_status.borrow());
        self.apply_paste_state();
        self.window.present();
    }

    fn apply_paste_state(&self) {
        if self.ctx.clipboard.can_auto_paste() {
            self.paste_state.set_text("Allowed");
            self.paste_row.set_subtitle("");
        } else {
            self.paste_state.set_text("Not available");
            self.paste_row.set_subtitle(PASTE_HELPER_MISSING);
        }
    }

    pub fn apply_portal_status(&self, status: &PortalShortcutsStatus) {
        let trigger = status.panel_trigger();
        set_trigger_caps(&self.key_caps, trigger);
        match status {
            PortalShortcutsStatus::Ready { .. } if trigger.is_some() => {
                self.key_row.set_subtitle("");
                self.copy_command_btn.set_visible(false);
            }
            PortalShortcutsStatus::Checking => {
                self.key_row.set_subtitle("");
                self.copy_command_btn.set_visible(false);
            }
            _ => {
                self.key_row.set_subtitle(KEY_NOT_BOUND);
                self.copy_command_btn.set_visible(true);
            }
        }
        let key = trigger.unwrap_or("your Yank key");
        self.try_it
            .set_text(&format!("Try it: copy this line, press {key}, then ↵"));
    }

    pub fn show_toast(&self, msg: &str) {
        self.toast_overlay.add_toast(adw::Toast::new(msg));
    }
}

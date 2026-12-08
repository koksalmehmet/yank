// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The digest card in the panel, and the Settings group that turns it on and sets its time.

use super::library::{DETAIL_SPACING, DetailActions, DetailView, TEXT_MARGIN, VIEW_HEIGHT};
use super::meeting::label;
use crate::app::AppContext;
use crate::sync::fields::DIGEST;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::rc::Rc;

const NOTHING_TODAY: &str = "Nothing to come back to today.";
const MINUTES_PER_HOUR: i64 = 60;
const LAST_HOUR: f64 = 23.0;
const LAST_MINUTE: f64 = 59.0;
const SAVE_FAILED: &str = "Could not save the setting";

fn link(text: &str, detail: &str, on_click: impl Fn() + 'static) -> gtk4::Button {
    let content = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    let title = gtk4::Label::new(Some(text));
    title.add_css_class("yank-row-title");
    title.set_xalign(0.0);
    title.set_wrap(true);
    content.append(&title);
    if !detail.is_empty() {
        let secondary = gtk4::Label::new(Some(detail));
        secondary.add_css_class("yank-row-secondary");
        secondary.set_xalign(0.0);
        content.append(&secondary);
    }
    let button = gtk4::Button::new();
    button.set_child(Some(&content));
    button.add_css_class("flat");
    button.set_margin_start(TEXT_MARGIN / 2);
    button.set_margin_end(TEXT_MARGIN / 2);
    button.connect_clicked(move |_| on_click());
    button
}

/// Today's card: what ended overnight, the to-dos still open, and a few saved things to come back to.
pub fn digest_view(ctx: &AppContext, actions: &DetailActions, open: Rc<dyn Fn(&str)>) -> DetailView {
    let digest = ctx.build_digest();
    let widget = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    let top = gtk4::Box::new(gtk4::Orientation::Horizontal, DETAIL_SPACING);
    top.add_css_class("yank-detail-header");
    let back = gtk4::Button::from_icon_name("go-previous-symbolic");
    back.add_css_class("flat");
    back.set_tooltip_text(Some("Back"));
    back.update_property(&[gtk4::accessible::Property::Label("Back")]);
    {
        let back_action = actions.back.clone();
        back.connect_clicked(move |_| back_action());
    }
    top.append(&back);
    let title = gtk4::Label::new(Some("Today"));
    title.add_css_class("yank-detail-title");
    title.set_xalign(0.0);
    top.append(&title);
    widget.append(&top);

    let body = gtk4::Box::new(gtk4::Orientation::Vertical, DETAIL_SPACING);
    if digest.is_empty() {
        body.append(&label(NOTHING_TODAY, "yank-row-secondary"));
    }
    if !digest.runs.is_empty() {
        body.append(&label("Agents", "yank-reader-meta"));
        for run in &digest.runs {
            let row = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
            row.append(&label(&run.title, "yank-row-title"));
            if !run.body.is_empty() {
                row.append(&label(&run.body, "yank-row-secondary"));
            }
            body.append(&row);
        }
    }
    if !digest.todos.is_empty() {
        body.append(&label("To-dos", "yank-reader-meta"));
        for todo in &digest.todos {
            let detail = match &todo.owner {
                Some(owner) => format!("{} · {owner}", todo.meeting),
                None => todo.meeting.clone(),
            };
            let open = open.clone();
            let meeting_id = todo.meeting_id.clone();
            body.append(&link(&todo.text, &detail, move || open(&meeting_id)));
        }
    }
    if !digest.resurfaced.is_empty() {
        body.append(&label("Come back to", "yank-reader-meta"));
        for item in &digest.resurfaced {
            let open = open.clone();
            let id = item.id.clone();
            body.append(&link(&item.title, item.kind, move || open(&id)));
        }
    }
    let scroller = gtk4::ScrolledWindow::builder()
        .min_content_height(VIEW_HEIGHT)
        .max_content_height(VIEW_HEIGHT)
        .hscrollbar_policy(gtk4::PolicyType::Never)
        .child(&body)
        .build();
    widget.append(&scroller);

    DetailView {
        widget,
        flush: Rc::new(|| {}),
        focus: back.upcast(),
    }
}

/// The Settings group: whether the card comes each morning, and when.
pub fn digest_group(ctx: &AppContext, dialog: &adw::PreferencesDialog) -> adw::PreferencesGroup {
    let setting = ctx.storage.borrow().synced_fields().digest();
    let group = adw::PreferencesGroup::builder().title("Daily digest").build();
    let enabled = adw::SwitchRow::builder()
        .title("Show a card each morning")
        .subtitle("Agent runs that ended, open to-dos from meetings, and a few saved things to revisit.")
        .active(setting.enabled)
        .build();
    let hour = adw::SpinRow::with_range(0.0, LAST_HOUR, 1.0);
    hour.set_title("Hour");
    hour.set_value((setting.minutes / MINUTES_PER_HOUR) as f64);
    let minute = adw::SpinRow::with_range(0.0, LAST_MINUTE, 1.0);
    minute.set_title("Minute");
    minute.set_value((setting.minutes % MINUTES_PER_HOUR) as f64);
    group.add(&enabled);
    group.add(&hour);
    group.add(&minute);

    let write = {
        let ctx = ctx.clone();
        let dialog = dialog.downgrade();
        let enabled = enabled.clone();
        let hour = hour.clone();
        let minute = minute.clone();
        Rc::new(move || {
            let minutes = hour.value() as i64 * MINUTES_PER_HOUR + minute.value() as i64;
            let value = serde_json::json!({ "enabled": enabled.is_active(), "minutes": minutes });
            if !ctx.set_synced_field(DIGEST, value)
                && let Some(dialog) = dialog.upgrade()
            {
                dialog.add_toast(adw::Toast::new(SAVE_FAILED));
            }
        })
    };
    {
        let write = write.clone();
        enabled.connect_active_notify(move |_| write());
    }
    {
        let write = write.clone();
        hour.connect_value_notify(move |_| write());
    }
    minute.connect_value_notify(move |_| write());
    group
}

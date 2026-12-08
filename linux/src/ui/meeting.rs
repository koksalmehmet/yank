// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! A meeting in the panel: the live transcript while it is recorded, and its summary, decisions, to-dos and
//! transcript afterwards.

use super::library::{DETAIL_SPACING, DetailActions, DetailView, TEXT_MARGIN, VIEW_HEIGHT, header, title_entry, wire_rename};
use crate::app::AppContext;
use crate::meeting;
use gtk4::glib;
use gtk4::prelude::*;
use std::cell::RefCell;
use std::rc::Rc;

const LIVE_REFRESH_SECONDS: u32 = 2;
const WAITING_FOR_SPEECH: &str = "Words appear here as they are said.";
const NO_TRANSCRIPT: &str = "No words were picked up.";
const NOTES_WORKING: &str = "Writing the notes";
const NOTES_DONE: &str = "Notes written";

pub(super) fn label(text: &str, css: &str) -> gtk4::Label {
    let label = gtk4::Label::new(Some(text));
    label.add_css_class(css);
    label.set_xalign(0.0);
    label.set_wrap(true);
    label.set_margin_start(TEXT_MARGIN);
    label.set_margin_end(TEXT_MARGIN);
    label.set_margin_top(DETAIL_SPACING);
    label
}

fn transcript_view(text: &str, accessible_name: &str) -> gtk4::TextView {
    let view = gtk4::TextView::builder()
        .editable(false)
        .cursor_visible(false)
        .wrap_mode(gtk4::WrapMode::Word)
        .top_margin(TEXT_MARGIN / 2)
        .bottom_margin(TEXT_MARGIN)
        .left_margin(TEXT_MARGIN)
        .right_margin(TEXT_MARGIN)
        .build();
    view.add_css_class("yank-reader-text");
    view.update_property(&[gtk4::accessible::Property::Label(accessible_name)]);
    view.buffer().set_text(text);
    view
}

fn scroller(child: &impl IsA<gtk4::Widget>) -> gtk4::ScrolledWindow {
    gtk4::ScrolledWindow::builder()
        .min_content_height(VIEW_HEIGHT)
        .max_content_height(VIEW_HEIGHT)
        .hscrollbar_policy(gtk4::PolicyType::Never)
        .child(child)
        .build()
}

/// The meeting being recorded, with what has been said so far.
pub fn live_view(ctx: &AppContext, actions: &DetailActions) -> DetailView {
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
    let title = gtk4::Label::new(Some("Recording a meeting"));
    title.add_css_class("yank-detail-title");
    title.set_hexpand(true);
    title.set_xalign(0.0);
    top.append(&title);
    let stop = gtk4::Button::with_label("Stop");
    stop.add_css_class("destructive-action");
    {
        let ctx = ctx.clone();
        let back_action = actions.back.clone();
        stop.connect_clicked(move |_| {
            ctx.toggle_meeting();
            back_action();
        });
    }
    top.append(&stop);
    widget.append(&top);

    let view = transcript_view(WAITING_FOR_SPEECH, "Live transcript");
    widget.append(&scroller(&view));

    let weak = view.downgrade();
    let ctx = ctx.clone();
    glib::timeout_add_seconds_local(LIVE_REFRESH_SECONDS, move || {
        let Some(view) = weak.upgrade() else {
            return glib::ControlFlow::Break;
        };
        let Some(lines) = ctx.live_meeting_lines() else {
            return glib::ControlFlow::Break;
        };
        if !lines.is_empty() {
            view.buffer().set_text(&meeting::transcript_text(&lines, &meeting::default_label));
        }
        glib::ControlFlow::Continue
    });

    DetailView {
        widget,
        flush: Rc::new(|| {}),
        focus: stop.upcast(),
    }
}

/// A finished meeting.
pub fn meeting_view(ctx: &AppContext, id: &str, actions: &DetailActions) -> Option<DetailView> {
    let stored = ctx.saved_record(id)?;
    let shared_id = Rc::new(RefCell::new(Some(id.to_string())));
    let title = title_entry(&stored.record.name());
    let header = header(ctx, &shared_id, &title, actions, None);
    wire_rename(ctx, &shared_id, &title);

    let widget = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    widget.append(&header);

    let notes = gtk4::Box::new(gtk4::Orientation::Vertical, DETAIL_SPACING);
    fill_notes(ctx, &notes, id);
    let body = gtk4::Box::new(gtk4::Orientation::Vertical, DETAIL_SPACING);
    body.append(&notes);
    let transcript = ctx.meeting_transcript(id);
    body.append(&transcript_view(
        if transcript.is_empty() { NO_TRANSCRIPT } else { transcript.as_str() },
        "Transcript",
    ));
    widget.append(&scroller(&body));

    let footer = gtk4::Box::new(gtk4::Orientation::Horizontal, DETAIL_SPACING);
    footer.add_css_class("yank-footer");
    footer.append(&gtk4::Box::builder().hexpand(true).build());
    if !transcript.is_empty()
        && let Some(agent) = ctx.chosen_agent_title()
    {
        let write = gtk4::Button::with_label(&format!("Write notes with {agent}"));
        write.add_css_class("flat");
        let ctx = ctx.clone();
        let notes = notes.clone();
        let id = id.to_string();
        write.connect_clicked(move |button| {
            button.set_sensitive(false);
            button.set_label(NOTES_WORKING);
            let button = button.clone();
            let ctx_done = ctx.clone();
            let notes = notes.clone();
            let id_done = id.clone();
            ctx.write_meeting_notes(&id, move |outcome| {
                button.set_sensitive(true);
                match outcome {
                    Ok(()) => {
                        button.set_label(NOTES_DONE);
                        fill_notes(&ctx_done, &notes, &id_done);
                    }
                    Err(message) => {
                        button.set_label("Write the notes again");
                        ctx_done.tell(&message);
                    }
                }
            });
        });
        footer.append(&write);
    }
    if meeting::has_recording(id) {
        let delete = gtk4::Button::with_label("Delete recording");
        delete.add_css_class("flat");
        let ctx = ctx.clone();
        let id = id.to_string();
        delete.connect_clicked(move |button| {
            ctx.delete_meeting_audio(&id);
            button.set_visible(false);
        });
        footer.append(&delete);
    }
    widget.append(&footer);

    Some(DetailView {
        widget,
        flush: Rc::new(|| {}),
        focus: title.upcast(),
    })
}

/// Shows the summary, the decisions and the to-dos, replacing what was shown.
fn fill_notes(ctx: &AppContext, notes: &gtk4::Box, id: &str) {
    while let Some(child) = notes.first_child() {
        notes.remove(&child);
    }
    let Some(stored) = ctx.saved_record(id) else {
        return;
    };
    let record = &stored.record;
    let summary = record.summary();
    if !summary.is_empty() {
        notes.append(&label("Summary", "yank-reader-meta"));
        notes.append(&label(&summary, "yank-row-title"));
    }
    let decisions = record.decisions();
    if !decisions.is_empty() {
        notes.append(&label("Decisions", "yank-reader-meta"));
        for decision in &decisions {
            notes.append(&label(decision, "yank-row-title"));
        }
    }
    let todos = record.todos();
    if !todos.is_empty() {
        notes.append(&label("To-dos", "yank-reader-meta"));
        for todo in todos {
            let text = match &todo.owner {
                Some(owner) => format!("{} ({owner})", todo.text),
                None => todo.text.clone(),
            };
            let check = gtk4::CheckButton::with_label(&text);
            check.set_active(todo.done);
            check.set_margin_start(TEXT_MARGIN);
            check.set_margin_end(TEXT_MARGIN);
            let ctx = ctx.clone();
            let id = id.to_string();
            check.connect_toggled(move |check| ctx.set_todo_done(&id, &todo.id, check.is_active()));
            notes.append(&check);
        }
    }
}

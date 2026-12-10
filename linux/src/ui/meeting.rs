// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! A meeting in the panel: the live transcript while it is recorded, and its summary, decisions, to-dos and
//! transcript afterwards.

use super::library::{DETAIL_SPACING, DetailActions, DetailView, TEXT_MARGIN, VIEW_HEIGHT, header, title_entry, wire_rename};
use crate::app::AppContext;
use crate::meeting::{self, DAY_AND_MONTH, Line, MILLIS_PER_SECOND, WEEKDAY, format_local};
use crate::sync::saved::{SavedRecord, Todo};
use gtk4::glib;
use gtk4::prelude::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;

const LIVE_REFRESH_SECONDS: u32 = 1;
const WAITING_FOR_SPEECH: &str = "Words appear here as they are said.";
const NO_TRANSCRIPT: &str = "No words were picked up.";
const NOTES_WORKING: &str = "Writing the notes";
const NOTES_DONE: &str = "Notes written";
/// Shown once notes were written here, since notes that arrived from another device were not.
const NOTES_NOTE: &str = "Written on this computer";
const SHOW_TRANSCRIPT: &str = "Show transcript";
const SHOW_NOTES: &str = "Show notes";
const SECONDS_PER_MINUTE: i64 = 60;
const SPEAKER_WIDTH_CHARS: i32 = 7;
/// A due day this many days after the meeting or sooner shows as a weekday.
const MAX_WEEKDAY_DAYS_AFTER: i64 = 6;
const OWNER_AND_DUE_SEPARATOR: &str = " · ";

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

fn scroller(child: &impl IsA<gtk4::Widget>) -> gtk4::ScrolledWindow {
    gtk4::ScrolledWindow::builder()
        .min_content_height(VIEW_HEIGHT)
        .max_content_height(VIEW_HEIGHT)
        .hscrollbar_policy(gtk4::PolicyType::Never)
        .child(child)
        .build()
}

/// A time in a meeting as "12:41": minutes, then seconds.
fn clock(milliseconds: i64) -> String {
    let seconds = milliseconds.max(0) / MILLIS_PER_SECOND;
    format!("{}:{:02}", seconds / SECONDS_PER_MINUTE, seconds % SECONDS_PER_MINUTE)
}

/// One line of a transcript: who said it, what, and when.
fn transcript_row(speaker: &str, line: &Line) -> gtk4::Box {
    let row = gtk4::Box::new(gtk4::Orientation::Horizontal, DETAIL_SPACING);
    row.set_margin_start(TEXT_MARGIN);
    row.set_margin_end(TEXT_MARGIN);
    row.set_margin_top(DETAIL_SPACING / 2);
    row.set_margin_bottom(DETAIL_SPACING / 2);
    let who = gtk4::Label::new(Some(speaker));
    who.add_css_class("yank-reader-meta");
    who.set_xalign(0.0);
    who.set_yalign(0.0);
    who.set_width_chars(SPEAKER_WIDTH_CHARS);
    who.set_max_width_chars(SPEAKER_WIDTH_CHARS);
    who.set_ellipsize(gtk4::pango::EllipsizeMode::End);
    row.append(&who);
    let text = gtk4::Label::new(Some(&line.text));
    text.add_css_class("yank-row-title");
    text.set_hexpand(true);
    text.set_xalign(0.0);
    text.set_wrap(true);
    text.set_selectable(true);
    row.append(&text);
    let at = gtk4::Label::new(Some(&clock(line.start)));
    at.add_css_class("yank-reader-meta");
    at.set_yalign(0.0);
    row.append(&at);
    row
}

/// Fills `list` with the lines, or with `empty` when there are none.
fn fill_transcript(list: &gtk4::Box, lines: &[(String, Line)], empty: &str) {
    while let Some(child) = list.first_child() {
        list.remove(&child);
    }
    if lines.is_empty() {
        list.append(&label(empty, "yank-row-secondary"));
        return;
    }
    for (speaker, line) in lines {
        list.append(&transcript_row(speaker, line));
    }
}

/// The meeting being recorded: its name, how long it has run, and who said what so far.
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
    let dot = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
    dot.add_css_class("yank-recording-dot");
    dot.set_valign(gtk4::Align::Center);
    top.append(&dot);
    let title = gtk4::Label::new(None);
    title.add_css_class("yank-detail-title");
    title.set_hexpand(true);
    title.set_xalign(0.0);
    title.set_ellipsize(gtk4::pango::EllipsizeMode::End);
    top.append(&title);
    let elapsed = gtk4::Label::new(None);
    elapsed.add_css_class("yank-reader-meta");
    top.append(&elapsed);
    let stop = gtk4::Button::with_label("Stop");
    stop.add_css_class("suggested-action");
    stop.add_css_class("yank-primary-btn");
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
    let status = gtk4::Label::new(None);
    status.add_css_class("yank-reader-meta");
    status.set_xalign(0.0);
    status.set_wrap(true);
    status.set_visible(false);
    widget.append(&status);

    let list = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    fill_transcript(&list, &[], WAITING_FOR_SPEECH);
    let scrolled = scroller(&list);
    widget.append(&scrolled);

    let shown = Cell::new(0usize);
    let list_weak = list.downgrade();
    let title_weak = title.downgrade();
    let elapsed_weak = elapsed.downgrade();
    let status_weak = status.downgrade();
    let scrolled_weak = scrolled.downgrade();
    let ctx = ctx.clone();
    let update = move || {
        let (Some(list), Some(title), Some(elapsed), Some(status), Some(scrolled)) = (
            list_weak.upgrade(),
            title_weak.upgrade(),
            elapsed_weak.upgrade(),
            status_weak.upgrade(),
            scrolled_weak.upgrade(),
        ) else {
            return glib::ControlFlow::Break;
        };
        let Some(live) = ctx.live_meeting() else {
            return glib::ControlFlow::Break;
        };
        title.set_text(&live.name);
        elapsed.set_text(&clock(crate::storage::now_millis() - live.started_ms));
        status.set_text(live.status.as_deref().unwrap_or_default());
        status.set_visible(live.status.is_some());
        if live.lines.len() != shown.get() {
            shown.set(live.lines.len());
            let named: Vec<(String, Line)> = live
                .lines
                .into_iter()
                .map(|line| (meeting::default_label(&line.speaker), line))
                .collect();
            fill_transcript(&list, &named, WAITING_FOR_SPEECH);
            let adjustment = scrolled.vadjustment();
            glib::idle_add_local_once(move || adjustment.set_value(adjustment.upper() - adjustment.page_size()));
        }
        glib::ControlFlow::Continue
    };
    let _ = update();
    glib::timeout_add_seconds_local(LIVE_REFRESH_SECONDS, update);

    DetailView {
        widget,
        flush: Rc::new(|| {}),
        focus: stop.upcast(),
    }
}

/// A to-do's owner and the day it is due, as "You · Fri", or "You · 19 Dec" when the day is more than a week
/// after the meeting. The person's own name shows as "You". `None` when it has neither.
fn todo_detail(todo: &Todo, record: &SavedRecord) -> Option<String> {
    let you = record
        .speakers()
        .into_iter()
        .find(|speaker| speaker.id == meeting::YOU)
        .map_or_else(|| meeting::default_label(meeting::YOU), |speaker| speaker.name);
    let owner = todo.owner.as_ref().map(|owner| {
        if *owner == you { meeting::default_label(meeting::YOU) } else { owner.clone() }
    });
    let due = todo.due.and_then(|due| {
        let days = meeting::days_after_meeting(record.meeting_began_ms(), due)?;
        let format = if (0..=MAX_WEEKDAY_DAYS_AFTER).contains(&days) { WEEKDAY } else { DAY_AND_MONTH };
        Some(format_local(due, format)).filter(|day| !day.is_empty())
    });
    let parts: Vec<String> = owner.into_iter().chain(due).collect();
    (!parts.is_empty()).then(|| parts.join(OWNER_AND_DUE_SEPARATOR))
}

/// A meeting's notes as plain text, for copying: the summary, the decisions and the to-dos.
fn notes_text(record: &SavedRecord) -> String {
    let mut parts: Vec<String> = Vec::new();
    let summary = record.summary();
    if !summary.is_empty() {
        parts.push(format!("Summary\n{summary}"));
    }
    let decisions = record.decisions();
    if !decisions.is_empty() {
        let lines: Vec<String> = decisions.iter().map(|decision| format!("- {decision}")).collect();
        parts.push(format!("Decisions\n{}", lines.join("\n")));
    }
    let todos = record.todos();
    if !todos.is_empty() {
        let lines: Vec<String> = todos
            .iter()
            .map(|todo| match todo_detail(todo, record) {
                Some(detail) => format!("- {} ({detail})", todo.text),
                None => format!("- {}", todo.text),
            })
            .collect();
        parts.push(format!("To-dos\n{}", lines.join("\n")));
    }
    parts.join("\n\n")
}

/// A finished meeting: its notes, or its transcript when the person asks for it.
pub fn meeting_view(ctx: &AppContext, id: &str, actions: &DetailActions) -> Option<DetailView> {
    let stored = ctx.saved_record(id)?;
    let shared_id = Rc::new(RefCell::new(Some(id.to_string())));
    let title = title_entry(&stored.record.name());
    let header = header(ctx, &shared_id, &title, actions, None);
    wire_rename(ctx, &shared_id, &title);

    let widget = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    widget.append(&header);

    let notes = gtk4::Box::new(gtk4::Orientation::Vertical, DETAIL_SPACING);
    let has_notes = fill_notes(ctx, &notes, id);
    let lines = ctx.named_meeting_lines(id);
    let transcript = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    fill_transcript(&transcript, &lines, NO_TRANSCRIPT);
    transcript.set_visible(false);
    let body = gtk4::Box::new(gtk4::Orientation::Vertical, DETAIL_SPACING);
    body.append(&notes);
    body.append(&transcript);
    widget.append(&scroller(&body));

    let footer = gtk4::Box::new(gtk4::Orientation::Horizontal, DETAIL_SPACING);
    footer.add_css_class("yank-footer");
    let note = gtk4::Label::new(None);
    note.add_css_class("yank-reader-meta");
    note.set_hexpand(true);
    note.set_xalign(0.0);
    footer.append(&note);

    let copy = gtk4::Button::with_label("Copy notes");
    copy.add_css_class("flat");
    copy.set_sensitive(has_notes);
    {
        let ctx = ctx.clone();
        let id = id.to_string();
        copy.connect_clicked(move |_| {
            let Some(stored) = ctx.saved_record(&id) else {
                return;
            };
            ctx.tell(if ctx.clipboard.copy_text(&notes_text(&stored.record)) { "Copied" } else { "Could not copy" });
        });
    }

    if !lines.is_empty() {
        let toggle = gtk4::Button::with_label(SHOW_TRANSCRIPT);
        toggle.add_css_class("flat");
        let notes = notes.clone();
        let transcript = transcript.clone();
        toggle.connect_clicked(move |button| {
            let showing_notes = notes.is_visible();
            notes.set_visible(!showing_notes);
            transcript.set_visible(showing_notes);
            button.set_label(if showing_notes { SHOW_NOTES } else { SHOW_TRANSCRIPT });
        });
        footer.append(&toggle);
    }
    footer.append(&copy);
    if !lines.is_empty()
        && let Some(agent) = ctx.chosen_agent_title()
    {
        let write = gtk4::Button::with_label(&format!("Write notes with {agent}"));
        write.add_css_class("flat");
        let ctx = ctx.clone();
        let notes = notes.clone();
        let copy = copy.clone();
        let note = note.clone();
        let id = id.to_string();
        write.connect_clicked(move |button| {
            button.set_sensitive(false);
            button.set_label(NOTES_WORKING);
            let button = button.clone();
            let ctx_done = ctx.clone();
            let notes = notes.clone();
            let copy = copy.clone();
            let note = note.clone();
            let id_done = id.clone();
            ctx.write_meeting_notes(&id, move |outcome| {
                button.set_sensitive(true);
                match outcome {
                    Ok(()) => {
                        button.set_label(NOTES_DONE);
                        copy.set_sensitive(fill_notes(&ctx_done, &notes, &id_done));
                        note.set_label(NOTES_NOTE);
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

/// Shows the summary, the decisions and the to-dos, replacing what was shown. True when there was something to show.
fn fill_notes(ctx: &AppContext, notes: &gtk4::Box, id: &str) -> bool {
    while let Some(child) = notes.first_child() {
        notes.remove(&child);
    }
    let Some(stored) = ctx.saved_record(id) else {
        return false;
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
            let row = gtk4::Box::new(gtk4::Orientation::Horizontal, DETAIL_SPACING);
            row.set_margin_start(TEXT_MARGIN);
            row.set_margin_end(TEXT_MARGIN);
            let check = gtk4::CheckButton::with_label(&todo.text);
            check.set_active(todo.done);
            check.set_hexpand(true);
            {
                let ctx = ctx.clone();
                let id = id.to_string();
                let todo_id = todo.id.clone();
                check.connect_toggled(move |check| ctx.set_todo_done(&id, &todo_id, check.is_active()));
            }
            row.append(&check);
            if let Some(detail) = todo_detail(&todo, record) {
                let owner = gtk4::Label::new(Some(&detail));
                owner.add_css_class("yank-reader-meta");
                row.append(&owner);
            }
            notes.append(&row);
        }
    }
    !notes_text(record).is_empty()
}

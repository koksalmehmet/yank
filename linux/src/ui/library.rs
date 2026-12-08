// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The note editor and the reader. Both open inside the panel, in place of the list.

use crate::app::AppContext;
use crate::library_ai::Request;
use crate::readable;
use crate::sync::saved::{KIND_MEETING, MAX_NOTE_BYTES, SavedRecord, derived_name, floor_char_boundary};
use gtk4::glib;
use gtk4::prelude::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

pub(super) const VIEW_HEIGHT: i32 = 340;
pub(super) const TEXT_MARGIN: i32 = 20;
const PARAGRAPH_GAP: i32 = 10;
const SAVE_DELAY_MS: u64 = 700;
const GROUP_CHOOSER_WIDTH: i32 = 240;
const GROUPS_SHOWN: usize = 8;
pub(super) const DETAIL_SPACING: i32 = 8;
const NEW_NOTE_TITLE: &str = "New note";
const NOTE_TOO_LONG: &str = "A note holds up to 64 KiB of text";
const NO_PAGE_TEXT: &str = "The text of this page is not on this computer.";
const RESUME_NOTE: &str = "Opens where you left off";
const DATE_FORMAT: &str = "%-d %b";

/// What a view needs from the panel that holds it.
#[derive(Clone)]
pub struct DetailActions {
    /// Goes back to the list.
    pub back: Rc<dyn Fn()>,
    /// Tells the panel an item was deleted, so that it can offer an undo.
    pub deleted: Rc<dyn Fn(SavedRecord)>,
}

pub struct DetailView {
    pub widget: gtk4::Box,
    /// Keeps what the person typed. Called when the view is left.
    pub flush: Rc<dyn Fn()>,
    /// Where the keyboard goes when the view opens.
    pub focus: gtk4::Widget,
}

/// A note, new when `id` is `None`. A new note is kept once it has some text.
pub fn note_editor(ctx: &AppContext, id: Option<String>, actions: &DetailActions) -> DetailView {
    let id = Rc::new(RefCell::new(id));
    let existing = id.borrow().as_deref().and_then(|id| ctx.saved_record(id));
    let text = existing.as_ref().map(|stored| stored.record.text()).unwrap_or_default();
    let name = existing.as_ref().map_or_else(|| NEW_NOTE_TITLE.to_string(), |stored| stored.record.name());

    let title = title_entry(&name);

    let view = gtk4::TextView::builder()
        .wrap_mode(gtk4::WrapMode::WordChar)
        .top_margin(TEXT_MARGIN)
        .bottom_margin(TEXT_MARGIN)
        .left_margin(TEXT_MARGIN)
        .right_margin(TEXT_MARGIN)
        .pixels_above_lines(PARAGRAPH_GAP / 2)
        .vexpand(true)
        .build();
    view.add_css_class("yank-note-text");
    view.update_property(&[gtk4::accessible::Property::Label("Note")]);
    let buffer = view.buffer();
    buffer.set_text(&text);
    let header = header(ctx, &id, &title, actions, Some(&buffer));

    let scroller = gtk4::ScrolledWindow::builder()
        .min_content_height(VIEW_HEIGHT)
        .max_content_height(VIEW_HEIGHT)
        .hscrollbar_policy(gtk4::PolicyType::Never)
        .child(&view)
        .build();

    let flush: Rc<dyn Fn()> = {
        let ctx = ctx.clone();
        let id = id.clone();
        let buffer = buffer.clone();
        Rc::new(move || {
            let (start, end) = buffer.bounds();
            let text = buffer.text(&start, &end, false).to_string();
            let current = id.borrow().clone();
            match current {
                Some(id) => ctx.change_note(&id, &text),
                None => *id.borrow_mut() = ctx.create_note(&text),
            }
        })
    };

    let generation = Rc::new(Cell::new(0u64));
    let trimming = Rc::new(Cell::new(false));
    {
        let ctx = ctx.clone();
        let id = id.clone();
        let title = title.clone();
        let flush = flush.clone();
        buffer.connect_changed(move |buffer| {
            if trimming.get() {
                return;
            }
            let (start, end) = buffer.bounds();
            let text = buffer.text(&start, &end, false).to_string();
            if text.len() > MAX_NOTE_BYTES {
                trimming.set(true);
                let keep = floor_char_boundary(&text, MAX_NOTE_BYTES);
                let mut from = buffer.iter_at_offset(text[..keep].chars().count() as i32);
                let mut to = buffer.end_iter();
                buffer.delete(&mut from, &mut to);
                trimming.set(false);
                ctx.tell(NOTE_TOO_LONG);
            }
            // While the note has no name of its own, its name follows its first line.
            let renamed = id
                .borrow()
                .as_deref()
                .and_then(|id| ctx.saved_record(id))
                .is_some_and(|stored| stored.record.is_renamed());
            if !renamed {
                let (start, end) = buffer.bounds();
                let first_line = derived_name(&buffer.text(&start, &end, false));
                if title.text().as_str() != first_line && !title.has_focus() {
                    title.set_text(&first_line);
                }
            }
            generation.set(generation.get() + 1);
            let seen = generation.get();
            let generation = generation.clone();
            let flush = flush.clone();
            glib::timeout_add_local_once(Duration::from_millis(SAVE_DELAY_MS), move || {
                if generation.get() == seen {
                    flush();
                }
            });
        });
    }
    wire_rename(ctx, &id, &title);

    let widget = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    widget.append(&header);
    widget.append(&scroller);
    DetailView {
        widget,
        flush,
        focus: view.upcast(),
    }
}

/// A saved page, with its text when this computer has it. `None` when the page is gone.
pub fn reader(ctx: &AppContext, id: &str, actions: &DetailActions) -> Option<DetailView> {
    let stored = ctx.saved_record(id)?;
    let record = &stored.record;
    let id = Rc::new(RefCell::new(Some(id.to_string())));
    let title = title_entry(&record.name());
    let header = header(ctx, &id, &title, actions, None);
    wire_rename(ctx, &id, &title);

    let text = ctx.saved_page_text(&record.id).unwrap_or_default();
    let address = record.address().unwrap_or_default();

    let widget = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    widget.append(&header);

    let meta = gtk4::Label::new(Some(&meta_line(record, &text)));
    meta.add_css_class("yank-reader-meta");
    meta.set_xalign(0.0);
    meta.set_margin_start(TEXT_MARGIN);
    meta.set_margin_end(TEXT_MARGIN);
    meta.set_margin_top(DETAIL_SPACING);
    widget.append(&meta);

    let view = gtk4::TextView::builder()
        .editable(false)
        .cursor_visible(false)
        .wrap_mode(gtk4::WrapMode::Word)
        .top_margin(TEXT_MARGIN / 2)
        .bottom_margin(TEXT_MARGIN)
        .left_margin(TEXT_MARGIN)
        .right_margin(TEXT_MARGIN)
        .pixels_above_lines(PARAGRAPH_GAP)
        .vexpand(true)
        .build();
    view.add_css_class("yank-reader-text");
    view.update_property(&[gtk4::accessible::Property::Label("Page text")]);
    let buffer = view.buffer();
    if text.is_empty() {
        buffer.set_text(NO_PAGE_TEXT);
    } else {
        buffer.set_text(&text);
        scroll_to_place(&view, &text, record.read_index());
    }
    let scroller = gtk4::ScrolledWindow::builder()
        .min_content_height(VIEW_HEIGHT)
        .max_content_height(VIEW_HEIGHT)
        .hscrollbar_policy(gtk4::PolicyType::Never)
        .child(&view)
        .build();
    widget.append(&scroller);

    let footer = gtk4::Box::new(gtk4::Orientation::Horizontal, DETAIL_SPACING);
    footer.add_css_class("yank-footer");
    if record.read_index() > 0 && !text.is_empty() {
        let place = gtk4::Label::new(Some(RESUME_NOTE));
        place.add_css_class("yank-reader-meta");
        place.set_hexpand(true);
        place.set_xalign(0.0);
        footer.append(&place);
    } else {
        footer.append(&gtk4::Box::builder().hexpand(true).build());
    }
    let open = gtk4::Button::with_label("Open original");
    open.add_css_class("flat");
    {
        let ctx = ctx.clone();
        open.connect_clicked(move |_| {
            if let Err(message) = AppContext::open_web_address(&address) {
                ctx.tell(&message);
            }
        });
    }
    footer.append(&open);
    if !text.is_empty() && crate::read_aloud::is_available() {
        footer.append(&read_aloud_button(ctx, record.id.clone()));
    }
    widget.append(&footer);

    Some(DetailView {
        widget,
        flush: Rc::new(|| {}),
        focus: view.upcast(),
    })
}

/// Starts reading the page aloud from where it stopped, and stops it.
fn read_aloud_button(ctx: &AppContext, id: String) -> gtk4::Button {
    const READ: &str = "Read aloud";
    const STOP: &str = "Stop reading";
    let button = gtk4::Button::with_label(if ctx.is_reading_page(&id) { STOP } else { READ });
    button.add_css_class("flat");
    let ctx = ctx.clone();
    button.connect_clicked(move |button| {
        if ctx.is_reading_page(&id) {
            ctx.stop_reading();
            button.set_label(READ);
        } else {
            ctx.read_page_aloud(&id);
            button.set_label(STOP);
        }
    });
    button
}

/// The group chooser: the groups there are, and a box for a new one.
pub fn group_chooser(ctx: &AppContext, id: &str, done: Rc<dyn Fn()>) -> gtk4::Box {
    let current = ctx.saved_record(id).and_then(|stored| stored.record.group());
    let chooser = gtk4::Box::new(gtk4::Orientation::Vertical, DETAIL_SPACING / 2);
    chooser.set_width_request(GROUP_CHOOSER_WIDTH);
    chooser.set_margin_top(DETAIL_SPACING);
    chooser.set_margin_bottom(DETAIL_SPACING);
    chooser.set_margin_start(DETAIL_SPACING);
    chooser.set_margin_end(DETAIL_SPACING);

    let entry = gtk4::Entry::builder().placeholder_text("New group").build();
    {
        let ctx = ctx.clone();
        let id = id.to_string();
        let done = done.clone();
        entry.connect_activate(move |entry| {
            let name = entry.text().trim().to_string();
            if !name.is_empty() {
                ctx.move_saved_to_group(&id, Some(&name));
                done();
            }
        });
    }
    chooser.append(&entry);

    for group in ctx.saved_groups().into_iter().take(GROUPS_SHOWN) {
        let chosen = current.as_deref().is_some_and(|current| current.eq_ignore_ascii_case(&group));
        let label = if chosen { format!("{group}  ✓") } else { group.clone() };
        let button = gtk4::Button::with_label(&label);
        button.add_css_class("flat");
        if let Some(child) = button.child().and_then(|child| child.downcast::<gtk4::Label>().ok()) {
            child.set_xalign(0.0);
        }
        let ctx = ctx.clone();
        let id = id.to_string();
        let done = done.clone();
        button.connect_clicked(move |_| {
            ctx.move_saved_to_group(&id, Some(&group));
            done();
        });
        chooser.append(&button);
    }

    if current.is_some() {
        let remove = gtk4::Button::with_label("Remove from group");
        remove.add_css_class("flat");
        let ctx = ctx.clone();
        let id = id.to_string();
        remove.connect_clicked(move |_| {
            ctx.move_saved_to_group(&id, None);
            done();
        });
        chooser.append(&remove);
    }
    chooser
}

pub(super) fn title_entry(name: &str) -> gtk4::Entry {
    let entry = gtk4::Entry::builder().text(name).hexpand(true).has_frame(false).build();
    entry.add_css_class("yank-detail-title");
    entry.update_property(&[gtk4::accessible::Property::Label("Name")]);
    entry
}

/// Keeps the name the person types in the title.
pub(super) fn wire_rename(ctx: &AppContext, id: &Rc<RefCell<Option<String>>>, title: &gtk4::Entry) {
    let rename = {
        let ctx = ctx.clone();
        let id = id.clone();
        move |entry: &gtk4::Entry| {
            let current = id.borrow().clone();
            if let Some(id) = current {
                let typed = entry.text().to_string();
                let unchanged = ctx.saved_record(&id).is_none_or(|stored| stored.record.name() == typed);
                if !unchanged && !typed.trim().is_empty() {
                    ctx.rename_saved(&id, &typed);
                }
            }
        }
    };
    title.connect_activate({
        let rename = rename.clone();
        move |entry| rename(entry)
    });
    let focus = gtk4::EventControllerFocus::new();
    focus.connect_leave({
        let title = title.downgrade();
        move |_| {
            if let Some(title) = title.upgrade() {
                rename(&title);
            }
        }
    });
    title.add_controller(focus);
}

/// Back, the name, the group and delete. `unsaved` is the text of a new note that is not kept yet: delete empties
/// it, so leaving does not keep it.
pub(super) fn header(
    ctx: &AppContext,
    id: &Rc<RefCell<Option<String>>>,
    title: &gtk4::Entry,
    actions: &DetailActions,
    unsaved: Option<&gtk4::TextBuffer>,
) -> gtk4::Box {
    let header = gtk4::Box::new(gtk4::Orientation::Horizontal, DETAIL_SPACING);
    header.add_css_class("yank-detail-header");

    let back = gtk4::Button::from_icon_name("go-previous-symbolic");
    back.add_css_class("flat");
    back.set_tooltip_text(Some("Back"));
    back.update_property(&[gtk4::accessible::Property::Label("Back")]);
    {
        let back_action = actions.back.clone();
        back.connect_clicked(move |_| back_action());
    }
    header.append(&back);
    header.append(title);

    let group = gtk4::MenuButton::builder()
        .icon_name("folder-symbolic")
        .tooltip_text("Group")
        .build();
    group.add_css_class("flat");
    group.update_property(&[gtk4::accessible::Property::Label("Group")]);
    let popover = gtk4::Popover::new();
    {
        let ctx = ctx.clone();
        let id = id.clone();
        popover.connect_show(move |popover| {
            let current = id.borrow().clone();
            let content = match current {
                Some(id) => {
                    let close = popover.downgrade();
                    group_chooser(&ctx, &id, Rc::new(move || {
                        if let Some(popover) = close.upgrade() {
                            popover.popdown();
                        }
                    }))
                    .upcast::<gtk4::Widget>()
                }
                None => {
                    let hint = gtk4::Label::new(Some("Write something first."));
                    hint.add_css_class("yank-row-secondary");
                    hint.set_margin_top(DETAIL_SPACING);
                    hint.set_margin_bottom(DETAIL_SPACING);
                    hint.set_margin_start(DETAIL_SPACING);
                    hint.set_margin_end(DETAIL_SPACING);
                    hint.upcast()
                }
            };
            popover.set_child(Some(&content));
        });
    }
    group.set_popover(Some(&popover));
    header.append(&group);
    if let Some(ask) = ask_menu(ctx, id) {
        header.append(&ask);
    }

    let delete = gtk4::Button::from_icon_name("user-trash-symbolic");
    delete.add_css_class("flat");
    delete.set_tooltip_text(Some("Delete"));
    delete.update_property(&[gtk4::accessible::Property::Label("Delete")]);
    {
        let ctx = ctx.clone();
        let id = id.clone();
        let actions = actions.clone();
        let unsaved = unsaved.cloned();
        delete.connect_clicked(move |_| {
            let current = id.borrow().clone();
            match current {
                Some(id) => {
                    if let Some(original) = ctx.delete_saved_item(&id) {
                        (actions.deleted)(original);
                    }
                }
                None => {
                    if let Some(buffer) = &unsaved {
                        buffer.set_text("");
                    }
                    (actions.back)();
                }
            }
        });
    }
    header.append(&delete);
    header
}

#[derive(Clone, Copy)]
enum AskChoice {
    Summarise,
    Group,
    Question,
}

impl AskChoice {
    const ALL: [AskChoice; 3] = [Self::Summarise, Self::Group, Self::Question];

    fn label(self) -> &'static str {
        match self {
            Self::Summarise => "Summarise",
            Self::Group => "Suggest a group",
            Self::Question => "Ask a question",
        }
    }
}

/// The questions the person may put to the agent they chose about this item. The item is sent only when one is
/// picked, and the menu names the agent. Not there when no agent is chosen.
fn ask_menu(ctx: &AppContext, id: &Rc<RefCell<Option<String>>>) -> Option<gtk4::MenuButton> {
    let is_meeting = id
        .borrow()
        .as_deref()
        .and_then(|id| ctx.saved_record(id))
        .is_some_and(|stored| stored.record.kind == KIND_MEETING);
    if is_meeting {
        return None;
    }
    let agent = ctx.chosen_agent_title()?;
    let menu = gtk4::MenuButton::builder()
        .icon_name("starred-symbolic")
        .tooltip_text(format!("Ask {agent}"))
        .build();
    menu.add_css_class("flat");
    menu.update_property(&[gtk4::accessible::Property::Label(&format!("Ask {agent}"))]);

    let list = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    let popover = gtk4::Popover::new();
    popover.set_child(Some(&list));
    for choice in AskChoice::ALL {
        let button = gtk4::Button::with_label(&format!("{} with {agent}", choice.label()));
        button.add_css_class("flat");
        let ctx = ctx.clone();
        let id = id.clone();
        let popover = popover.clone();
        let menu = menu.clone();
        button.connect_clicked(move |_| {
            popover.popdown();
            let Some(id) = id.borrow().clone() else {
                ctx.tell("Write something first.");
                return;
            };
            let parent = menu.upcast_ref::<gtk4::Widget>();
            match choice {
                AskChoice::Summarise => ctx.ask_about_item(&id, Request::Summarise, parent),
                AskChoice::Group => ctx.ask_about_item(&id, Request::SuggestGroup(ctx.saved_groups()), parent),
                AskChoice::Question => ctx.ask_question_about_item(&id, parent),
            }
        });
        list.append(&button);
    }
    menu.set_popover(Some(&popover));
    Some(menu)
}

/// "studio.blog · 8 min read · saved 7 Nov"
fn meta_line(record: &SavedRecord, text: &str) -> String {
    let mut parts: Vec<String> = Vec::new();
    if let Some(address) = record.address() {
        let rest = address.split_once("://").map_or(address.as_str(), |(_, rest)| rest);
        parts.push(rest.split(['/', '?', '#']).next().unwrap_or(rest).to_string());
    }
    if !text.is_empty() {
        parts.push(format!("{} min read", readable::reading_minutes(text)));
    }
    if let Ok(saved) = glib::DateTime::from_unix_local(record.created_at_ms / 1000)
        && let Ok(date) = saved.format(DATE_FORMAT)
    {
        parts.push(format!("saved {date}"));
    }
    parts.join(" · ")
}

/// Brings the sentence the person stopped at to the top of the view.
fn scroll_to_place(view: &gtk4::TextView, text: &str, sentence: usize) {
    if sentence == 0 {
        return;
    }
    let Some(range) = readable::sentences(text).into_iter().nth(sentence) else {
        return;
    };
    let offset = text[..range.start].chars().count() as i32;
    let view = view.clone();
    glib::idle_add_local_once(move || {
        let buffer = view.buffer();
        let mark = buffer.create_mark(None, &buffer.iter_at_offset(offset), true);
        view.scroll_to_mark(&mark, 0.0, true, 0.0, 0.0);
    });
}

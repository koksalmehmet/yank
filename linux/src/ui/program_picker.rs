// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! A list of the programs that are running, to pick the one the computer is kept awake for.

use crate::keep_awake::Program;
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;

const TITLE: &str = "Keep awake until it ends";
const SEARCH_HINT: &str = "Search running programs";
const DIALOG_WIDTH: i32 = 520;
const DIALOG_HEIGHT: i32 = 480;
const MARGIN: i32 = 12;

/// Shows the programs and calls `on_choose` with the one the person picks, or with `None` when they close the
/// list without picking.
pub fn choose_program(parent: Option<&gtk4::Widget>, programs: Vec<Program>, on_choose: impl Fn(Option<Program>) + 'static) {
    let dialog = adw::Dialog::builder()
        .title(TITLE)
        .content_width(DIALOG_WIDTH)
        .content_height(DIALOG_HEIGHT)
        .build();
    let on_choose: Rc<dyn Fn(Option<Program>)> = Rc::new(on_choose);
    let chosen = Rc::new(Cell::new(false));
    let list = gtk4::ListBox::builder().selection_mode(gtk4::SelectionMode::None).build();
    list.add_css_class("boxed-list");
    let haystacks: Vec<String> = programs
        .iter()
        .map(|program| format!("{} {}", program.name, program.command_line).to_lowercase())
        .collect();
    for program in programs {
        let row = adw::ActionRow::builder()
            .title(glib::markup_escape_text(&program.name))
            .subtitle(glib::markup_escape_text(&program.command_line))
            .subtitle_lines(1)
            .activatable(true)
            .build();
        let dialog = dialog.clone();
        let on_choose = on_choose.clone();
        let chosen = chosen.clone();
        row.connect_activated(move |_| {
            chosen.set(true);
            on_choose(Some(program.clone()));
            dialog.close();
        });
        list.append(&row);
    }

    let query = Rc::new(RefCell::new(String::new()));
    {
        let query = query.clone();
        list.set_filter_func(move |row| {
            usize::try_from(row.index())
                .ok()
                .and_then(|index| haystacks.get(index))
                .is_some_and(|haystack| haystack.contains(query.borrow().as_str()))
        });
    }
    let search = gtk4::SearchEntry::builder().placeholder_text(SEARCH_HINT).build();
    {
        let list = list.clone();
        search.connect_search_changed(move |entry| {
            *query.borrow_mut() = entry.text().to_lowercase();
            list.invalidate_filter();
        });
    }
    let scroller = gtk4::ScrolledWindow::builder().vexpand(true).child(&list).build();
    let body = gtk4::Box::new(gtk4::Orientation::Vertical, MARGIN);
    body.set_margin_top(MARGIN);
    body.set_margin_bottom(MARGIN);
    body.set_margin_start(MARGIN);
    body.set_margin_end(MARGIN);
    body.append(&search);
    body.append(&scroller);
    let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
    wrapper.append(&adw::HeaderBar::new());
    wrapper.append(&body);
    dialog.set_child(Some(&wrapper));
    dialog.connect_closed(move |_| {
        if !chosen.get() {
            on_choose(None);
        }
    });
    dialog.present(parent);
}

// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! Shows an agent's answer as a card: a table, a list, a chart or text, and the buttons that copy text.

use crate::cards::{Body, Card, ChartKind, Point};
use gtk4::cairo;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::rc::Rc;

const CARD_SPACING: i32 = 12;
const TABLE_COLUMN_SPACING: u32 = 18;
const TABLE_ROW_SPACING: u32 = 6;
const BAR_ROW_SPACING: i32 = 8;
const BAR_LABEL_WIDTH_CHARS: i32 = 14;
const LINE_CHART_HEIGHT: i32 = 140;
const LINE_WIDTH: f64 = 2.0;
const LINE_PADDING: f64 = 8.0;
const LINE_POINT_RADIUS: f64 = 3.0;
const LINE_ALPHA: f64 = 0.9;

/// The card as a widget, with a footer that says where the answer came from and offers to copy it or ask again.
/// `on_copy` receives the text of a button that was pressed.
pub fn card_widget<C: Fn(&str) + 'static, A: Fn() + 'static>(
    card: &Card,
    source: &str,
    on_copy: C,
    on_ask_again: A,
) -> gtk4::Widget {
    let column = gtk4::Box::new(gtk4::Orientation::Vertical, CARD_SPACING);
    match &card.body {
        Body::Table { title, columns, rows } => {
            add_title(&column, title);
            column.append(&table(columns, rows));
        }
        Body::List { title, items } => {
            add_title(&column, title);
            column.append(&list(items));
        }
        Body::Chart { kind, title, points } => {
            add_title(&column, title);
            match kind {
                ChartKind::Bar => column.append(&bars(points)),
                ChartKind::Line => column.append(&line(points)),
            }
        }
        Body::Text { text } => column.append(&selectable_label(text)),
    }
    column.append(&footer(card, source, Rc::new(on_copy), on_ask_again));
    column.upcast()
}

fn add_title(column: &gtk4::Box, title: &str) {
    if title.is_empty() {
        return;
    }
    let label = gtk4::Label::new(Some(title));
    label.add_css_class("heading");
    label.set_xalign(0.0);
    label.set_wrap(true);
    column.append(&label);
}

fn selectable_label(text: &str) -> gtk4::Label {
    let label = gtk4::Label::new(Some(text));
    label.set_xalign(0.0);
    label.set_wrap(true);
    label.set_selectable(true);
    label
}

fn table(columns: &[String], rows: &[Vec<String>]) -> gtk4::Widget {
    let grid = gtk4::Grid::new();
    grid.set_column_spacing(TABLE_COLUMN_SPACING);
    grid.set_row_spacing(TABLE_ROW_SPACING);
    for (x, name) in columns.iter().enumerate() {
        let header = gtk4::Label::new(Some(name));
        header.add_css_class("heading");
        header.set_xalign(0.0);
        grid.attach(&header, x as i32, 0, 1, 1);
    }
    for (y, row) in rows.iter().enumerate() {
        for (x, cell) in row.iter().enumerate() {
            grid.attach(&selectable_label(cell), x as i32, y as i32 + 1, 1, 1);
        }
    }
    let scroller = gtk4::ScrolledWindow::new();
    scroller.set_policy(gtk4::PolicyType::Automatic, gtk4::PolicyType::Never);
    scroller.set_propagate_natural_height(true);
    scroller.set_child(Some(&grid));
    scroller.upcast()
}

fn list(items: &[crate::cards::ListItem]) -> gtk4::Widget {
    let list = gtk4::ListBox::new();
    list.add_css_class("boxed-list");
    list.set_selection_mode(gtk4::SelectionMode::None);
    for item in items {
        let row = adw::ActionRow::builder().title(glib_escape(&item.title)).subtitle(glib_escape(&item.detail)).build();
        row.set_title_selectable(true);
        row.set_subtitle_selectable(true);
        list.append(&row);
    }
    list.upcast()
}

/// Row titles are read as markup, so what an agent wrote is escaped first.
fn glib_escape(text: &str) -> String {
    gtk4::glib::markup_escape_text(text).to_string()
}

fn bars(points: &[Point]) -> gtk4::Widget {
    let largest = points.iter().map(|point| point.value).fold(f64::MIN_POSITIVE, f64::max);
    let column = gtk4::Box::new(gtk4::Orientation::Vertical, BAR_ROW_SPACING);
    for point in points {
        let row = gtk4::Box::new(gtk4::Orientation::Horizontal, CARD_SPACING);
        let name = gtk4::Label::new(Some(&point.label));
        name.set_xalign(0.0);
        name.set_width_chars(BAR_LABEL_WIDTH_CHARS);
        name.set_max_width_chars(BAR_LABEL_WIDTH_CHARS);
        name.set_ellipsize(gtk4::pango::EllipsizeMode::End);
        row.append(&name);
        let bar = gtk4::LevelBar::for_interval(0.0, largest);
        bar.set_value(point.value.max(0.0));
        bar.set_hexpand(true);
        bar.set_valign(gtk4::Align::Center);
        row.append(&bar);
        let value = gtk4::Label::new(Some(&format_value(point.value)));
        value.add_css_class("dim-label");
        row.append(&value);
        column.append(&row);
    }
    column.upcast()
}

fn line(points: &[Point]) -> gtk4::Widget {
    let column = gtk4::Box::new(gtk4::Orientation::Vertical, TABLE_ROW_SPACING as i32);
    let area = gtk4::DrawingArea::new();
    area.set_content_height(LINE_CHART_HEIGHT);
    area.set_hexpand(true);
    let values: Vec<f64> = points.iter().map(|point| point.value).collect();
    area.set_draw_func(move |area, cr, width, height| draw_line(area, cr, width, height, &values));
    column.append(&area);

    let ends = gtk4::Box::new(gtk4::Orientation::Horizontal, CARD_SPACING);
    let first = points.first().map(|point| point.label.as_str()).unwrap_or_default();
    let last = points.last().map(|point| point.label.as_str()).unwrap_or_default();
    let start = gtk4::Label::new(Some(first));
    start.add_css_class("dim-label");
    start.set_hexpand(true);
    start.set_xalign(0.0);
    let end = gtk4::Label::new(Some(last));
    end.add_css_class("dim-label");
    ends.append(&start);
    ends.append(&end);
    column.append(&ends);
    column.upcast()
}

fn draw_line(area: &gtk4::DrawingArea, cr: &cairo::Context, width: i32, height: i32, values: &[f64]) {
    let colour = area.color();
    cr.set_source_rgba(
        f64::from(colour.red()),
        f64::from(colour.green()),
        f64::from(colour.blue()),
        LINE_ALPHA,
    );
    cr.set_line_width(LINE_WIDTH);
    let lowest = values.iter().copied().fold(f64::MAX, f64::min);
    let highest = values.iter().copied().fold(f64::MIN, f64::max);
    let span = (highest - lowest).max(f64::MIN_POSITIVE);
    let drawable_width = f64::from(width) - 2.0 * LINE_PADDING;
    let drawable_height = f64::from(height) - 2.0 * LINE_PADDING;
    let steps = (values.len().saturating_sub(1)).max(1) as f64;
    let position = |index: usize, value: f64| {
        (
            LINE_PADDING + drawable_width * index as f64 / steps,
            LINE_PADDING + drawable_height * (1.0 - (value - lowest) / span),
        )
    };
    for (index, value) in values.iter().enumerate() {
        let (x, y) = position(index, *value);
        if index == 0 {
            cr.move_to(x, y);
        } else {
            cr.line_to(x, y);
        }
    }
    if let Err(err) = cr.stroke() {
        eprintln!("yank: could not draw a chart: {err}");
        return;
    }
    for (index, value) in values.iter().enumerate() {
        let (x, y) = position(index, *value);
        cr.arc(x, y, LINE_POINT_RADIUS, 0.0, std::f64::consts::TAU);
        if let Err(err) = cr.fill() {
            eprintln!("yank: could not draw a chart: {err}");
            return;
        }
    }
}

fn format_value(value: f64) -> String {
    if value.fract() == 0.0 {
        format!("{value:.0}")
    } else {
        format!("{value:.2}")
    }
}

/// The source line, the buttons the agent asked for, the button that copies the whole answer, and "Ask again".
fn footer<A: Fn() + 'static>(card: &Card, source: &str, on_copy: Rc<dyn Fn(&str)>, on_ask_again: A) -> gtk4::Widget {
    let row = gtk4::Box::new(gtk4::Orientation::Horizontal, CARD_SPACING);
    let from = gtk4::Label::new(Some(source));
    from.add_css_class("dim-label");
    from.set_hexpand(true);
    from.set_xalign(0.0);
    from.set_ellipsize(gtk4::pango::EllipsizeMode::End);
    row.append(&from);
    let copy_title = card.copy_title();
    for action in card.actions.iter().filter(|action| action.title != copy_title) {
        row.append(&copy_button(&action.title, action.copy.clone(), on_copy.clone()));
    }
    row.append(&copy_button(copy_title, card.plain_text(), on_copy));
    let again = gtk4::Button::with_label("Ask again");
    again.connect_clicked(move |_| on_ask_again());
    row.append(&again);
    row.upcast()
}

fn copy_button(title: &str, text: String, on_copy: Rc<dyn Fn(&str)>) -> gtk4::Button {
    let button = gtk4::Button::with_label(title);
    button.connect_clicked(move |_| on_copy(&text));
    button
}

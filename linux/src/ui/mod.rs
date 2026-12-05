// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

pub mod clipboard_window;
pub mod first_run;
pub mod launcher;
pub mod preferences;

use crate::theme::animations_enabled;
use gtk4::cairo;
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use qrcode::QrCode;
use std::cell::Cell;
use std::f64::consts::PI;
use std::rc::Rc;
use std::time::Duration;

const BRAND_AMBER_R: f64 = 251.0 / 255.0;
const BRAND_AMBER_G: f64 = 191.0 / 255.0;
const BRAND_AMBER_B: f64 = 36.0 / 255.0;

pub fn brand_glyph_widget(size: i32) -> gtk4::DrawingArea {
    let area = gtk4::DrawingArea::new();
    area.set_content_width(size);
    area.set_content_height(size);
    area.set_valign(gtk4::Align::Center);
    area.set_draw_func(|_area, cr, w, h| {
        let s = f64::from(w.min(h)) / 24.0;
        cr.scale(s, s);
        rounded_rect(cr, 9.5, 9.5, 11.5, 11.5, 2.8);
        cr.set_source_rgba(0.42, 0.40, 0.37, 0.55);
        let _ = cr.fill();
        rounded_rect(cr, 3.0, 3.0, 11.5, 11.5, 2.8);
        cr.set_source_rgba(0.95, 0.94, 0.91, 0.95);
        let _ = cr.fill_preserve();
        cr.set_source_rgba(0.42, 0.40, 0.37, 0.45);
        cr.set_line_width(1.1);
        let _ = cr.stroke();
        cr.set_source_rgb(BRAND_AMBER_R, BRAND_AMBER_G, BRAND_AMBER_B);
        cr.set_line_width(2.2);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.move_to(16.0, 16.0);
        cr.line_to(9.5, 9.5);
        cr.move_to(13.5, 9.5);
        cr.line_to(9.5, 9.5);
        cr.line_to(9.5, 13.5);
        let _ = cr.stroke();
    });
    area
}

pub fn app_icon_widget(size: i32) -> gtk4::DrawingArea {
    let area = gtk4::DrawingArea::new();
    area.set_content_width(size);
    area.set_content_height(size);
    area.set_halign(gtk4::Align::Center);
    area.set_valign(gtk4::Align::Center);
    area.set_draw_func(|_area, cr, w, h| {
        let s = f64::from(w.min(h)) / 1024.0;
        cr.scale(s, s);
        rounded_rect(cr, 0.0, 0.0, 1024.0, 1024.0, 224.0);
        cr.set_source_rgb(28.0 / 255.0, 28.0 / 255.0, 30.0 / 255.0);
        let _ = cr.fill();
        rounded_rect(cr, 420.0, 420.0, 350.0, 350.0, 80.0);
        cr.set_source_rgba(1.0, 1.0, 1.0, 0.32);
        let _ = cr.fill();
        rounded_rect(cr, 255.0, 255.0, 350.0, 350.0, 80.0);
        cr.set_source_rgb(1.0, 1.0, 1.0);
        let _ = cr.fill();
        cr.set_source_rgb(BRAND_AMBER_R, BRAND_AMBER_G, BRAND_AMBER_B);
        cr.set_line_width(52.0);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);
        cr.move_to(660.0, 660.0);
        cr.line_to(470.0, 470.0);
        cr.move_to(560.0, 470.0);
        cr.line_to(470.0, 470.0);
        cr.line_to(470.0, 560.0);
        let _ = cr.stroke();
    });
    area
}

pub fn wordmark_widget() -> gtk4::Box {
    let bx = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
    bx.set_halign(gtk4::Align::Center);
    let yank = gtk4::Label::new(Some("Yank"));
    yank.add_css_class("yank-wordmark");
    let dot = gtk4::Label::new(Some("."));
    dot.add_css_class("yank-wordmark-dot");
    bx.append(&yank);
    bx.append(&dot);
    bx
}

pub fn key_cap_group(keys: &[&str]) -> gtk4::Box {
    let bx = gtk4::Box::new(gtk4::Orientation::Horizontal, 3);
    bx.set_valign(gtk4::Align::Center);
    for key in keys {
        let lbl = gtk4::Label::new(Some(key));
        lbl.add_css_class("yank-kbd");
        bx.append(&lbl);
    }
    bx
}

pub fn flash_key_caps(container: &gtk4::Box) {
    if !animations_enabled() {
        return;
    }
    let mut child = container.first_child();
    let mut caps = Vec::new();
    while let Some(widget) = child {
        widget.add_css_class("pressed");
        caps.push(widget.clone());
        child = widget.next_sibling();
    }
    glib::timeout_add_local_once(Duration::from_millis(120), move || {
        for widget in caps {
            widget.remove_css_class("pressed");
        }
    });
}

pub fn animated_tick_widget(size: i32) -> (gtk4::DrawingArea, Rc<dyn Fn()>) {
    let progress = Rc::new(Cell::new(0.0f64));
    let area = gtk4::DrawingArea::new();
    area.set_content_width(size);
    area.set_content_height(size);
    area.set_valign(gtk4::Align::Center);

    let p_draw = progress.clone();
    area.set_draw_func(move |_area, cr, w, h| {
        let p = p_draw.get().clamp(0.0, 1.0);
        if p <= 0.0 {
            return;
        }
        let s = f64::from(w.min(h)) / 20.0;
        cr.scale(s, s);
        if adw::StyleManager::default().is_dark() {
            cr.set_source_rgb(72.0 / 255.0, 187.0 / 255.0, 120.0 / 255.0);
        } else {
            cr.set_source_rgb(37.0 / 255.0, 112.0 / 255.0, 74.0 / 255.0);
        }
        cr.set_line_width(2.2);
        cr.set_line_cap(cairo::LineCap::Round);
        cr.set_line_join(cairo::LineJoin::Round);

        let x0 = 4.0;
        let y0 = 10.5;
        let x1 = 8.2;
        let y1 = 14.8;
        let x2 = 16.0;
        let y2 = 5.5;

        let first_leg = (p / 0.42).clamp(0.0, 1.0);
        cr.move_to(x0, y0);
        cr.line_to(x0 + (x1 - x0) * first_leg, y0 + (y1 - y0) * first_leg);
        if p > 0.42 {
            let second_leg = ((p - 0.42) / 0.58).clamp(0.0, 1.0);
            cr.line_to(x1 + (x2 - x1) * second_leg, y1 + (y2 - y1) * second_leg);
        }
        let _ = cr.stroke();
    });

    let p_trigger = progress;
    let area_trigger = area.clone();
    let trigger: Rc<dyn Fn()> = Rc::new(move || {
        if !animations_enabled() {
            p_trigger.set(1.0);
            area_trigger.queue_draw();
            return;
        }
        p_trigger.set(0.05);
        area_trigger.queue_draw();
        let p_step = p_trigger.clone();
        let area_step = area_trigger.clone();
        glib::timeout_add_local(Duration::from_millis(16), move || {
            let next = (p_step.get() + 0.075).min(1.0);
            p_step.set(next);
            area_step.queue_draw();
            if next >= 1.0 {
                glib::ControlFlow::Break
            } else {
                glib::ControlFlow::Continue
            }
        });
    });

    (area, trigger)
}

pub fn color_swatch_widget(css_color: &str, size: i32) -> gtk4::DrawingArea {
    let parsed = gtk4::gdk::RGBA::parse(css_color)
        .unwrap_or_else(|_| gtk4::gdk::RGBA::new(0.98, 0.75, 0.14, 1.0));
    let area = gtk4::DrawingArea::new();
    area.set_content_width(size);
    area.set_content_height(size);
    area.set_valign(gtk4::Align::Center);
    area.add_css_class("yank-swatch");
    area.set_draw_func(move |_area, cr, w, h| {
        rounded_rect(cr, 0.5, 0.5, f64::from(w) - 1.0, f64::from(h) - 1.0, 6.0);
        cr.set_source_rgba(
            f64::from(parsed.red()),
            f64::from(parsed.green()),
            f64::from(parsed.blue()),
            f64::from(parsed.alpha()),
        );
        let _ = cr.fill();
    });
    area
}

pub fn qr_code_widget(data: &str, size: i32) -> gtk4::DrawingArea {
    let code = QrCode::new(data.as_bytes()).ok();
    let area = gtk4::DrawingArea::new();
    area.set_content_width(size);
    area.set_content_height(size);
    area.set_halign(gtk4::Align::Center);
    area.set_draw_func(move |_area, cr, w, h| {
        cr.set_source_rgb(1.0, 1.0, 1.0);
        rounded_rect(cr, 0.0, 0.0, f64::from(w), f64::from(h), 9.0);
        let _ = cr.fill();
        let Some(ref qr) = code else {
            return;
        };
        let modules = qr.width();
        let quiet = 3usize;
        let total = modules + quiet * 2;
        let cell = f64::from(w.min(h)) / (total as f64);
        cr.set_source_rgb(0.10, 0.10, 0.09);
        for y in 0..modules {
            for x in 0..modules {
                if qr[(x, y)] == qrcode::Color::Dark {
                    cr.rectangle(
                        (x + quiet) as f64 * cell,
                        (y + quiet) as f64 * cell,
                        cell.ceil(),
                        cell.ceil(),
                    );
                    let _ = cr.fill();
                }
            }
        }
    });
    area
}

fn rounded_rect(cr: &cairo::Context, x: f64, y: f64, w: f64, h: f64, r: f64) {
    let r = r.min(w / 2.0).min(h / 2.0);
    cr.new_sub_path();
    cr.arc(x + w - r, y + r, r, -PI / 2.0, 0.0);
    cr.arc(x + w - r, y + h - r, r, 0.0, PI / 2.0);
    cr.arc(x + r, y + h - r, r, PI / 2.0, PI);
    cr.arc(x + r, y + r, r, PI, 3.0 * PI / 2.0);
    cr.close_path();
}

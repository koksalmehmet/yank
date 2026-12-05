// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

pub mod clipboard_window;
pub mod first_run;
pub mod launcher;
pub mod preferences;

use crate::theme::animations_enabled;
use gtk4::cairo;
use gtk4::gdk;
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use qrcode::QrCode;
use std::cell::{Cell, RefCell};
use std::f64::consts::PI;
use std::rc::Rc;
use std::time::{Duration, Instant};

const BRAND_AMBER_R: f64 = 251.0 / 255.0;
const BRAND_AMBER_G: f64 = 191.0 / 255.0;
const BRAND_AMBER_B: f64 = 36.0 / 255.0;
const HOLD_DURATION_MS: u64 = 900;
const MONITOR_EDGE_MARGIN: i32 = 32;
const MIN_CLAMPED_WIDTH: i32 = 320;

pub fn clamped_window_width(preferred: i32) -> i32 {
    let Some(display) = gdk::Display::default() else {
        return preferred;
    };
    let Some(obj) = display.monitors().item(0) else {
        return preferred;
    };
    let Ok(monitor) = obj.downcast::<gdk::Monitor>() else {
        return preferred;
    };
    let max_width = (monitor.geometry().width() - MONITOR_EDGE_MARGIN).max(MIN_CLAMPED_WIDTH);
    preferred.min(max_width)
}

pub fn format_countdown(expires_unix: u64, now_unix: u64) -> (u64, String) {
    let remaining = expires_unix.saturating_sub(now_unix);
    (
        remaining,
        format!("{}:{:02}", remaining / 60, remaining % 60),
    )
}

pub fn format_grouped_code(code: &str, groups_per_line: usize) -> String {
    let groups: Vec<&str> = code.split('-').filter(|g| !g.is_empty()).collect();
    if groups.len() <= groups_per_line || groups_per_line == 0 {
        return code.to_string();
    }
    groups
        .chunks(groups_per_line)
        .map(|chunk| chunk.join("-"))
        .collect::<Vec<_>>()
        .join("\n")
}

pub fn brand_glyph_widget(size: i32) -> gtk4::DrawingArea {
    let area = gtk4::DrawingArea::builder()
        .accessible_role(gtk4::AccessibleRole::Img)
        .content_width(size)
        .content_height(size)
        .valign(gtk4::Align::Center)
        .build();
    area.update_property(&[gtk4::accessible::Property::Label("Yank")]);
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
    let area = gtk4::DrawingArea::builder()
        .accessible_role(gtk4::AccessibleRole::Img)
        .content_width(size)
        .content_height(size)
        .halign(gtk4::Align::Center)
        .valign(gtk4::Align::Center)
        .build();
    area.update_property(&[gtk4::accessible::Property::Label("Yank icon")]);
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

pub fn trigger_tokens(trigger: &str) -> Vec<&str> {
    let trimmed = trigger.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    if trimmed.contains('+') {
        trimmed
            .split('+')
            .map(str::trim)
            .filter(|part| !part.is_empty())
            .collect()
    } else {
        vec![trimmed]
    }
}

pub fn set_trigger_caps(container: &gtk4::Box, trigger: Option<&str>) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
    let tokens = trigger.map(trigger_tokens).unwrap_or_default();
    if tokens.is_empty() {
        container.set_visible(false);
        return;
    }
    for token in tokens {
        let lbl = gtk4::Label::new(Some(token));
        lbl.add_css_class("yank-kbd");
        container.append(&lbl);
    }
    container.set_visible(true);
}

pub fn focused_widget_is_button(window: &adw::ApplicationWindow) -> bool {
    let Some(focused) = gtk4::prelude::GtkWindowExt::focus(window) else {
        return false;
    };
    focused.downcast_ref::<gtk4::Button>().is_some()
        || focused.ancestor(gtk4::Button::static_type()).is_some()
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
    let area = gtk4::DrawingArea::builder()
        .accessible_role(gtk4::AccessibleRole::Img)
        .content_width(size)
        .content_height(size)
        .valign(gtk4::Align::Center)
        .build();
    area.update_property(&[gtk4::accessible::Property::Label("Not set")]);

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
        area_trigger.update_property(&[gtk4::accessible::Property::Label("Done")]);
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
    let area = gtk4::DrawingArea::builder()
        .accessible_role(gtk4::AccessibleRole::Img)
        .content_width(size)
        .content_height(size)
        .valign(gtk4::Align::Center)
        .build();
    area.update_property(&[gtk4::accessible::Property::Label(&format!(
        "Colour {css_color}"
    ))]);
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
    let area = gtk4::DrawingArea::builder()
        .accessible_role(gtk4::AccessibleRole::Img)
        .content_width(size)
        .content_height(size)
        .halign(gtk4::Align::Center)
        .build();
    area.update_property(&[gtk4::accessible::Property::Label("Pairing QR code")]);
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

pub fn hold_confirm_button(label: &str, on_confirm: Rc<dyn Fn()>) -> gtk4::Box {
    let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 2);
    wrapper.set_halign(gtk4::Align::End);

    let progress = Rc::new(Cell::new(0.0f64));
    let timer: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
    let fired = Rc::new(Cell::new(false));
    let holding = Rc::new(Cell::new(false));

    let fill = gtk4::DrawingArea::new();
    fill.set_hexpand(true);
    fill.set_vexpand(true);
    {
        let p = progress.clone();
        fill.set_draw_func(move |_area, cr, w, h| {
            let frac = p.get().clamp(0.0, 1.0);
            if frac <= 0.0 {
                return;
            }
            cr.set_source_rgba(0.0, 0.0, 0.0, 0.22);
            cr.rectangle(0.0, 0.0, f64::from(w) * frac, f64::from(h));
            let _ = cr.fill();
        });
    }

    let lbl = gtk4::Label::new(Some(label));
    lbl.set_margin_start(16);
    lbl.set_margin_end(16);
    lbl.set_margin_top(6);
    lbl.set_margin_bottom(6);

    let overlay = gtk4::Overlay::new();
    overlay.set_child(Some(&fill));
    overlay.add_overlay(&lbl);

    let btn = gtk4::Button::new();
    btn.set_child(Some(&overlay));
    btn.add_css_class("suggested-action");
    btn.add_css_class("yank-primary-btn");
    btn.add_css_class("yank-hold-btn");
    btn.update_property(&[
        gtk4::accessible::Property::Label(label),
        gtk4::accessible::Property::Description("Hold for 0.9 seconds to confirm"),
    ]);

    let hint = gtk4::Label::new(Some("Hold"));
    hint.add_css_class("yank-row-secondary");
    hint.set_halign(gtk4::Align::Center);

    let start_hold: Rc<dyn Fn()> = {
        let progress = progress.clone();
        let timer = timer.clone();
        let fired = fired.clone();
        let holding = holding.clone();
        let fill = fill.clone();
        let hint = hint.clone();
        let on_confirm = on_confirm.clone();
        Rc::new(move || {
            if fired.get() || holding.get() {
                return;
            }
            holding.set(true);
            let started = Instant::now();
            let p_tick = progress.clone();
            let timer_tick = timer.clone();
            let fired_tick = fired.clone();
            let holding_tick = holding.clone();
            let fill_tick = fill.clone();
            let hint_tick = hint.clone();
            let cb_tick = on_confirm.clone();
            let animated = animations_enabled();
            let source_id = glib::timeout_add_local(Duration::from_millis(16), move || {
                let elapsed = started.elapsed().as_millis() as f64;
                let frac = (elapsed / HOLD_DURATION_MS as f64).clamp(0.0, 1.0);
                p_tick.set(if animated { frac } else if frac >= 1.0 { 1.0 } else { 0.35 });
                fill_tick.queue_draw();
                if frac >= 1.0 {
                    fired_tick.set(true);
                    holding_tick.set(false);
                    let _ = timer_tick.borrow_mut().take();
                    hint_tick.set_text("Saved");
                    cb_tick();
                    glib::ControlFlow::Break
                } else {
                    glib::ControlFlow::Continue
                }
            });
            if let Some(prev) = timer.borrow_mut().replace(source_id) {
                prev.remove();
            }
        })
    };

    let cancel_hold: Rc<dyn Fn()> = {
        let progress = progress.clone();
        let timer = timer.clone();
        let fired = fired.clone();
        let holding = holding.clone();
        let fill = fill.clone();
        let hint = hint.clone();
        Rc::new(move || {
            if fired.get() {
                return;
            }
            let was_holding = holding.replace(false);
            if let Some(prev) = timer.borrow_mut().take() {
                prev.remove();
            }
            progress.set(0.0);
            fill.queue_draw();
            if was_holding {
                hint.set_text("Hold to confirm");
            }
        })
    };

    let click = gtk4::GestureClick::new();
    click.set_button(1);
    click.set_propagation_phase(gtk4::PropagationPhase::Capture);
    {
        let start = start_hold.clone();
        click.connect_pressed(move |_, _, _, _| start());
    }
    {
        let cancel = cancel_hold.clone();
        click.connect_released(move |_, _, _, _| cancel());
    }
    {
        let cancel = cancel_hold.clone();
        click.connect_stopped(move |_| cancel());
    }
    {
        let cancel = cancel_hold.clone();
        click.connect_unpaired_release(move |_, _, _, _, _| cancel());
    }
    btn.add_controller(click);

    let key_ctrl = gtk4::EventControllerKey::new();
    {
        let start = start_hold;
        key_ctrl.connect_key_pressed(move |_, key, _, _| {
            if matches!(key, gdk::Key::space | gdk::Key::Return | gdk::Key::KP_Enter) {
                start();
                return glib::Propagation::Stop;
            }
            glib::Propagation::Proceed
        });
    }
    {
        let cancel = cancel_hold;
        key_ctrl.connect_key_released(move |_, key, _, _| {
            if matches!(key, gdk::Key::space | gdk::Key::Return | gdk::Key::KP_Enter) {
                cancel();
            }
        });
    }
    btn.add_controller(key_ctrl);

    wrapper.append(&btn);
    wrapper.append(&hint);
    wrapper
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

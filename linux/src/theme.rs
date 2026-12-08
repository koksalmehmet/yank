// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use gtk4::gdk;
use libadwaita as adw;
use std::cell::RefCell;

pub mod space {
    pub const XXS: i32 = 2;
    pub const XS: i32 = 4;
    pub const SM: i32 = 6;
    pub const MD: i32 = 8;
    pub const XL: i32 = 16;
}

pub mod radius {
    pub const XS: i32 = 4;
    pub const SM: i32 = 6;
    pub const MD: i32 = 9;
    pub const LG: i32 = 13;
    pub const WINDOW: i32 = 18;
    pub const LAUNCHER_WINDOW: i32 = 24;
}

pub mod motion {
    pub const QUICK_MS: u32 = 140;
}

mod type_scale {
    pub const CAPTION: &str = "0.6875rem";
    pub const CONTROL: &str = "0.75rem";
    pub const BODY: &str = "0.8125rem";
    pub const INPUT: &str = "0.875rem";
    pub const STAT: &str = "1.25rem";
}

const AMBER_RGB: (u8, u8, u8) = (251, 191, 36);
const AMBER_FILL: &str = "#FBBF24";
const AMBER_INK_LIGHT: &str = "#826312";
const AMBER_INK_DARK: &str = "#FBBF24";
const ON_AMBER: &str = "#1A1916";

thread_local! {
    static ACTIVE_CSS: RefCell<Option<gtk4::CssProvider>> = const { RefCell::new(None) };
}

pub fn animations_enabled() -> bool {
    gtk4::Settings::default()
        .map(|s| s.is_gtk_enable_animations())
        .unwrap_or(true)
}

pub fn apply_theme() {
    install_css(adw::StyleManager::default().is_dark(), animations_enabled());
}

pub fn install_theme_watchers() {
    adw::StyleManager::default().connect_dark_notify(|sm| {
        install_css(sm.is_dark(), animations_enabled());
    });

    if let Some(gtk_settings) = gtk4::Settings::default() {
        gtk_settings.connect_gtk_enable_animations_notify(|gs| {
            install_css(
                adw::StyleManager::default().is_dark(),
                gs.is_gtk_enable_animations(),
            );
        });
    }
}

fn install_css(is_dark: bool, animated: bool) {
    let Some(display) = gdk::Display::default() else {
        return;
    };
    let (r, g, b) = AMBER_RGB;
    let accent_bg = AMBER_FILL;
    let accent_color = if is_dark { AMBER_INK_DARK } else { AMBER_INK_LIGHT };
    let accent_fg = ON_AMBER;
    let panel_bg = if is_dark { "#1A1916" } else { "#F6F2EC" };
    let panel_border = if is_dark {
        "rgba(255, 255, 255, 0.12)"
    } else {
        "rgba(26, 25, 22, 0.12)"
    };
    let rule = if is_dark { "#33302B" } else { "#E7E0D5" };
    let secondary = if is_dark { "#9C948A" } else { "#6E665A" };
    let secondary_selected = if is_dark { "#BDB5AB" } else { "#5C554B" };
    let danger = if is_dark { "#FF6B5A" } else { "#C2371F" };
    let kbd_bg = if is_dark {
        "rgba(255, 255, 255, 0.09)"
    } else {
        "rgba(255, 255, 255, 0.78)"
    };
    let kbd_border = if is_dark {
        "rgba(255, 255, 255, 0.20)"
    } else {
        "rgba(26, 25, 22, 0.16)"
    };
    let selection_bg = format!("rgba({r}, {g}, {b}, 0.22)");
    let transition_row = if animated {
        format!("background-color {}ms ease", motion::QUICK_MS)
    } else {
        "none".to_string()
    };

    let s_xxs = space::XXS;
    let s_xs = space::XS;
    let s_sm = space::SM;
    let s_md = space::MD;
    let s_xl = space::XL;
    let r_xs = radius::XS;
    let r_sm = radius::SM;
    let r_md = radius::MD;
    let r_lg = radius::LG;
    let r_win = radius::WINDOW;
    let r_launcher = radius::LAUNCHER_WINDOW;
    let t_caption = type_scale::CAPTION;
    let t_control = type_scale::CONTROL;
    let t_body = type_scale::BODY;
    let t_input = type_scale::INPUT;
    let t_stat = type_scale::STAT;

    let css = format!(
        r#"
:root {{
  --accent-bg-color: {accent_bg};
  --accent-color: {accent_color};
  --accent-fg-color: {accent_fg};
}}

window.yank-floating {{
  background-color: {panel_bg};
  border: 1px solid {panel_border};
  border-radius: {r_win}px;
  min-height: 0px;
}}

window.yank-floating.yank-launcher-window {{
  border-radius: {r_launcher}px;
}}

.yank-panel {{
  background-color: {panel_bg};
  border-radius: {r_launcher}px;
}}

.yank-search-bar {{
  min-height: 52px;
  padding: 0 {s_xl}px;
}}

.yank-search-bar:focus-within {{
  outline: 2px solid {accent_color};
  outline-offset: -2px;
}}

entry.yank-search-entry {{
  background: transparent;
  border: none;
  box-shadow: none;
  outline: none;
  font-size: {t_stat};
  font-weight: 400;
  padding: 0;
  min-height: 44px;
}}

entry.yank-filter-entry {{
  background: transparent;
  border: none;
  box-shadow: none;
  outline: none;
  font-size: {t_body};
  padding: 0;
  min-height: 32px;
}}

.yank-action-popover entry.yank-filter-entry:focus-within {{
  outline: 2px solid {accent_color};
  outline-offset: 2px;
  border-radius: {r_sm}px;
}}

.yank-section-title {{
  color: {secondary};
  font-size: {t_caption};
  font-weight: 600;
  padding: {s_sm}px {s_md}px {s_xxs}px {s_md}px;
}}

list.yank-list {{
  background: transparent;
  padding: {s_sm}px {s_md}px;
}}

list.yank-list > row {{
  border-radius: {r_md}px;
  padding: 0 {s_md}px;
  margin: {s_xxs}px 0;
  transition: {transition_row};
}}

list.yank-list > row.yank-launcher-row {{
  min-height: 40px;
}}

list.yank-list > row:selected {{
  background-color: {selection_bg};
  color: inherit;
}}

list.yank-list > row:selected label.yank-row-secondary {{
  color: {secondary_selected};
}}

list.yank-list > row.yank-marked {{
  box-shadow: inset 3px 0 0 {accent_color};
}}

.yank-row-title {{
  font-size: {t_input};
}}

.yank-row-secondary {{
  color: {secondary};
  font-size: {t_control};
}}

.yank-inline-error {{
  color: {danger};
  font-size: {t_control};
}}

.yank-divider {{
  background-color: {rule};
  min-height: 1px;
  margin: {s_xs}px {s_md}px;
}}

.yank-footer {{
  min-height: 34px;
  padding: {s_xs}px {s_xl}px;
  border-top: 1px solid {rule};
  color: {secondary};
  font-size: {t_control};
}}

.yank-detail-header {{
  min-height: 52px;
  padding: 0 {s_xl}px;
  border-bottom: 1px solid {rule};
}}

entry.yank-detail-title {{
  background: transparent;
  border: none;
  box-shadow: none;
  outline: none;
  font-size: {t_stat};
  font-weight: 400;
  padding: 0;
  min-height: 44px;
}}

.yank-note-text,
.yank-note-text text {{
  background: transparent;
  font-size: {t_input};
}}

.yank-reader-text {{
  font-size: {t_input};
  line-height: 1.55;
}}

.yank-reader-meta {{
  color: {secondary};
  font-size: {t_control};
}}

.yank-kbd {{
  background-color: {kbd_bg};
  border: 1px solid {kbd_border};
  border-radius: {r_xs}px;
  padding: {s_xxs}px {s_sm}px;
  font-size: {t_caption};
  font-weight: 500;
  min-height: 18px;
}}

.yank-swatch {{
  border-radius: {r_sm}px;
  border: 1px solid {panel_border};
}}

.yank-code-mono {{
  font-family: monospace;
  font-size: {t_input};
  font-weight: 600;
  letter-spacing: 0.04em;
}}

.yank-action-popover contents {{
  padding: {s_sm}px;
  border-radius: {r_lg}px;
}}

.yank-destructive {{
  color: {danger};
}}

.yank-recording-dot {{
  background-color: {danger};
  border-radius: 50%;
  min-width: 8px;
  min-height: 8px;
}}

button.yank-primary-btn {{
  background-color: {accent_bg};
  color: {accent_fg};
  font-weight: 600;
}}

button.yank-hold-btn {{
  padding: 0;
  min-height: 36px;
  min-width: 128px;
  border-radius: {r_md}px;
  overflow: hidden;
}}

"#
    );

    ACTIVE_CSS.with(|slot| {
        if let Some(prev) = slot.borrow_mut().take() {
            gtk4::style_context_remove_provider_for_display(&display, &prev);
        }
        let provider = gtk4::CssProvider::new();
        provider.load_from_string(&css);
        gtk4::style_context_add_provider_for_display(
            &display,
            &provider,
            gtk4::STYLE_PROVIDER_PRIORITY_APPLICATION,
        );
        *slot.borrow_mut() = Some(provider);
    });
}

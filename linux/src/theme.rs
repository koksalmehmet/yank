// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::config::{AccentChoice, AppearanceMode, Settings};
use gtk4::gdk;
use libadwaita as adw;
use std::cell::RefCell;

thread_local! {
    static ACTIVE_CSS: RefCell<Option<gtk4::CssProvider>> = const { RefCell::new(None) };
}

pub fn animations_enabled() -> bool {
    gtk4::Settings::default()
        .map(|s| s.is_gtk_enable_animations())
        .unwrap_or(true)
}

pub fn apply_theme(settings: &Settings) {
    let style_manager = adw::StyleManager::default();
    let scheme = match settings.appearance {
        AppearanceMode::System => adw::ColorScheme::Default,
        AppearanceMode::Light => adw::ColorScheme::ForceLight,
        AppearanceMode::Dark => adw::ColorScheme::ForceDark,
    };
    style_manager.set_color_scheme(scheme);

    let is_dark = style_manager.is_dark();
    install_css(settings.accent, is_dark, animations_enabled());
}

pub fn install_theme_watchers(settings: std::rc::Rc<std::cell::RefCell<Settings>>) {
    let style_manager = adw::StyleManager::default();
    let settings_dark = settings.clone();
    style_manager.connect_dark_notify(move |sm| {
        if let Ok(s) = settings_dark.try_borrow() {
            install_css(s.accent, sm.is_dark(), animations_enabled());
        }
    });

    if let Some(gtk_settings) = gtk4::Settings::default() {
        let settings_anim = settings;
        gtk_settings.connect_gtk_enable_animations_notify(move |gs| {
            if let Ok(s) = settings_anim.try_borrow() {
                let sm = adw::StyleManager::default();
                install_css(s.accent, sm.is_dark(), gs.is_gtk_enable_animations());
            }
        });
    }
}

fn install_css(accent: AccentChoice, is_dark: bool, animated: bool) {
    let Some(display) = gdk::Display::default() else {
        return;
    };
    let (r, g, b) = accent.rgb();
    let accent_bg = accent.hex();
    let accent_color = if is_dark {
        accent.dark_ink_hex()
    } else {
        accent.light_ink_hex()
    };
    let accent_fg = accent.on_accent_hex();
    let panel_bg = if is_dark { "#1A1916" } else { "#F6F2EC" };
    let panel_border = if is_dark {
        "rgba(255, 255, 255, 0.12)"
    } else {
        "rgba(26, 25, 22, 0.12)"
    };
    let rule = if is_dark {
        "rgba(255, 255, 255, 0.10)"
    } else {
        "rgba(26, 25, 22, 0.10)"
    };
    let secondary = if is_dark { "#9C948A" } else { "#6E665A" };
    let secondary_selected = if is_dark { "#BDB5AB" } else { "#5C554B" };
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
        "background-color 140ms ease, transform 180ms cubic-bezier(0.2, 0.9, 0.3, 1), opacity 160ms ease"
    } else {
        "none"
    };
    let transition_kbd = if animated {
        "transform 90ms ease, background-color 120ms ease"
    } else {
        "none"
    };
    let row_enter_anim = if animated {
        "@keyframes yank-row-slide { from { opacity: 0.0; transform: translateY(4px); } to { opacity: 1.0; transform: translateY(0px); } }"
    } else {
        ""
    };
    let row_anim_rule = if animated {
        "animation: yank-row-slide 170ms cubic-bezier(0.2, 0.9, 0.3, 1);"
    } else {
        ""
    };

    let css = format!(
        r#"
:root {{
  --accent-bg-color: {accent_bg};
  --accent-color: {accent_color};
  --accent-fg-color: {accent_fg};
}}

{row_enter_anim}

window.yank-floating {{
  background-color: {panel_bg};
  border: 1px solid {panel_border};
  border-radius: 18px;
  min-height: 0px;
}}

.yank-panel {{
  background-color: {panel_bg};
  border-radius: 18px;
}}

.yank-clipboard-panel {{
  background-color: {panel_bg};
  border-radius: 18px;
}}

.yank-preview-pane {{
  background-color: {panel_bg};
  border: 1px solid {panel_border};
  border-radius: 13px;
  padding: 16px;
}}

.yank-search-bar {{
  min-height: 52px;
  padding: 0 16px;
}}

.yank-search-bar.unfolded {{
  border-bottom: 1px solid {rule};
}}

.yank-search-bar:focus-within,
.yank-filter-bar:focus-within {{
  outline: 2px solid {accent_color};
  outline-offset: -2px;
}}

.yank-filter-bar {{
  min-height: 40px;
  padding: 4px 12px;
  border-bottom: 1px solid {rule};
}}

entry.yank-search-entry {{
  background: transparent;
  border: none;
  box-shadow: none;
  outline: none;
  font-size: 20px;
  font-weight: 400;
  padding: 0;
  min-height: 44px;
}}

entry.yank-filter-entry {{
  background: transparent;
  border: none;
  box-shadow: none;
  outline: none;
  font-size: 13px;
  padding: 0;
  min-height: 32px;
}}

.yank-action-popover entry.yank-filter-entry:focus-within {{
  outline: 2px solid {accent_color};
  outline-offset: 2px;
  border-radius: 6px;
}}

.yank-prefix-pill {{
  background-color: {accent_bg};
  color: {accent_fg};
  border-radius: 6px;
  padding: 2px 8px;
  font-size: 12px;
  font-weight: 600;
}}

.yank-section-title {{
  color: {secondary};
  font-size: 11px;
  font-weight: 600;
  padding: 6px 8px 2px 8px;
}}

list.yank-list {{
  background: transparent;
  padding: 6px 8px;
}}

list.yank-list > row {{
  border-radius: 9px;
  padding: 0 8px;
  margin: 2px 0;
  transition: {transition_row};
  {row_anim_rule}
}}

list.yank-list > row.yank-launcher-row {{
  min-height: 40px;
}}

list.yank-list > row.yank-clip-row {{
  min-height: 34px;
}}

list.yank-list > row:selected {{
  background-color: {selection_bg};
  color: inherit;
}}

list.yank-list > row:selected label.yank-row-secondary {{
  color: {secondary_selected};
}}

.yank-row-title {{
  font-size: 14px;
}}

.yank-clip-title {{
  font-size: 13px;
}}

.yank-row-secondary {{
  color: {secondary};
  font-size: 12px;
}}

.yank-divider {{
  background-color: {rule};
  min-height: 1px;
  margin: 4px 8px;
}}

.yank-footer {{
  min-height: 34px;
  padding: 4px 16px;
  border-top: 1px solid {rule};
  color: {secondary};
  font-size: 12px;
}}

.yank-kbd {{
  background-color: {kbd_bg};
  border: 1px solid {kbd_border};
  border-radius: 4px;
  padding: 2px 6px;
  font-size: 11px;
  font-weight: 500;
  min-height: 18px;
  transition: {transition_kbd};
}}

.yank-kbd.pressed {{
  transform: translateY(1px) scale(0.95);
  background-color: {selection_bg};
  border-color: {accent_color};
}}

.yank-swatch {{
  border-radius: 6px;
  border: 1px solid {panel_border};
}}

.yank-wordmark {{
  font-family: "Noto Serif", "Nimbus Roman", Georgia, serif;
  font-size: 24px;
  font-weight: 600;
  letter-spacing: -0.02em;
}}

.yank-wordmark-dot {{
  font-family: "Noto Serif", "Nimbus Roman", Georgia, serif;
  font-size: 24px;
  font-weight: 600;
  color: {accent_color};
}}

.yank-accent-swatch {{
  min-width: 24px;
  min-height: 24px;
  border-radius: 999px;
  padding: 0;
  border: 2px solid transparent;
}}

.yank-accent-swatch:focus-visible {{
  outline: 2px solid {accent_color};
  outline-offset: 2px;
}}

.yank-accent-swatch.active {{
  border-color: {accent_color};
  box-shadow: 0 0 0 2px {panel_bg} inset;
}}

.yank-code-mono {{
  font-family: monospace;
  font-size: 14px;
  font-weight: 600;
  letter-spacing: 0.04em;
}}

.yank-action-popover contents {{
  padding: 6px;
  border-radius: 13px;
}}

.yank-destructive {{
  color: @error_color;
}}

button.yank-primary-btn {{
  background-color: {accent_bg};
  color: {accent_fg};
  font-weight: 600;
}}

button.yank-accent-amber {{ background-color: #FBBF24; }}
button.yank-accent-terracotta {{ background-color: #E2683C; }}
button.yank-accent-rose {{ background-color: #F43F5E; }}
button.yank-accent-plum {{ background-color: #A855F7; }}
button.yank-accent-indigo {{ background-color: #6366F1; }}
button.yank-accent-teal {{ background-color: #14B8A6; }}
button.yank-accent-forest {{ background-color: #22A06B; }}
button.yank-accent-graphite {{ background-color: #64748B; }}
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

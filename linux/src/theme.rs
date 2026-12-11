use gtk4::gdk;
use libadwaita as adw;
use std::cell::RefCell;
use std::ffi::{CString, c_char, c_int, c_void};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

pub mod space {
    pub const XXS: i32 = 2;
    pub const XS: i32 = 4;
    pub const SM: i32 = 6;
    pub const MD: i32 = 8;
    pub const LG: i32 = 12;
    pub const XL: i32 = 16;
}

pub mod radius {
    pub const BLOCK: i32 = 28;
    pub const IDENTITY: i32 = 22;
    pub const CARD: i32 = 18;
    pub const INSET: i32 = 12;
    pub const TILE: i32 = 14;
    pub const KEY: i32 = 8;
    pub const SWATCH: i32 = 6;
    pub const PILL: i32 = 22;
}

pub mod metrics {
    pub const FIELD_HEIGHT: i32 = 64;
    pub const ROW_HEIGHT: i32 = 44;
    pub const SETTINGS_ROW_HEIGHT: i32 = 56;
    pub const BUTTON_HEIGHT: i32 = 44;
    pub const TILE_SIZE: i32 = 44;
    pub const TILE_MARK_SIZE: i32 = 28;
    pub const TOGGLE_WIDTH: i32 = 44;
    pub const TOGGLE_HEIGHT: i32 = 26;
    pub const TOGGLE_KNOB: i32 = 20;
    pub const KEY_SIZE: i32 = 24;
    pub const BLOCK_INSET: i32 = 22;
}

pub mod motion {
    pub const QUICK_MS: u32 = 140;
}

mod type_scale {
    pub const SMALL: &str = "13px";
    pub const BODY: &str = "16px";
    pub const LARGE: &str = "22px";
    pub const HEADING: &str = "28px";
}

mod font {
    pub const SANS: &str = "\"DM Sans\", sans-serif";
    pub const DISPLAY: &str = "\"Bricolage Grotesque\", \"DM Sans\", sans-serif";
}

const GROUND: &str = "#040444";
const HIGHLIGHT: &str = "#FF9B42";
const ON_HIGHLIGHT: &str = "#14110F";
const ON_GROUND: &str = "#F2EEE6";
const ON_GROUND_MUTED: &str = "rgba(242, 238, 230, 0.62)";
const WASH: &str = "rgba(255, 255, 255, 0.10)";
const KNOB_SHADOW: &str = "0 1px 2px rgba(0, 0, 0, 0.25)";

const FONT_DIR: &str = "fonts";
const DM_SANS_FILE: &str = "DMSans-Variable.ttf";
const BRICOLAGE_FILE: &str = "BricolageGrotesque-Variable.ttf";
const DM_SANS_BYTES: &[u8] = include_bytes!("../data/fonts/dmsans/DMSans-Variable.ttf");
const BRICOLAGE_BYTES: &[u8] = include_bytes!("../data/fonts/bricolage/BricolageGrotesque-Variable.ttf");

const ICON_DIR: &str = "icons";
const MARK_ICON_PATH: &str = "hicolor/scalable/status/app.yank.Yank-symbolic.svg";
const MARK_ICON_BYTES: &[u8] = include_bytes!("../data/icons/hicolor/scalable/status/app.yank.Yank-symbolic.svg");

#[link(name = "fontconfig")]
unsafe extern "C" {
    fn FcConfigAppFontAddFile(config: *mut c_void, file: *const c_char) -> c_int;
}

struct Palette {
    canvas: &'static str,
    card: &'static str,
    text: &'static str,
    secondary: &'static str,
    divider: &'static str,
    fill: &'static str,
    control_border: &'static str,
    tint: &'static str,
    danger: &'static str,
    card_shadow: &'static str,
    accent_text: &'static str,
    toggle_track_on: &'static str,
    toggle_knob_on: &'static str,
}

fn palette(is_dark: bool) -> Palette {
    if is_dark {
        Palette {
            canvas: "#1B1815",
            card: "#26221E",
            text: "#F2EEE6",
            secondary: "#A89F93",
            divider: "rgba(242, 238, 230, 0.10)",
            fill: "rgba(242, 238, 230, 0.08)",
            control_border: "#6E675E",
            tint: "#4D3824",
            danger: "#FF6B5A",
            card_shadow: "0 12px 32px -16px rgba(0, 0, 0, 0.7)",
            accent_text: HIGHLIGHT,
            toggle_track_on: HIGHLIGHT,
            toggle_knob_on: ON_HIGHLIGHT,
        }
    } else {
        Palette {
            canvas: "#F2EEE6",
            card: "#FFFFFF",
            text: "#14110F",
            secondary: "#625B52",
            divider: "#E7E1D5",
            fill: "#E7E1D5",
            control_border: "#847F75",
            tint: "#FFEBD9",
            danger: "#A42B18",
            card_shadow: "0 12px 32px -16px rgba(20, 17, 15, 0.25)",
            accent_text: ON_HIGHLIGHT,
            toggle_track_on: GROUND,
            toggle_knob_on: HIGHLIGHT,
        }
    }
}

thread_local! {
    static ACTIVE_CSS: RefCell<Option<gtk4::CssProvider>> = const { RefCell::new(None) };
}

pub fn animations_enabled() -> bool {
    gtk4::Settings::default()
        .map(|s| s.is_gtk_enable_animations())
        .unwrap_or(true)
}

pub fn apply_theme() {
    register_fonts();
    register_icons();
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

fn register_fonts() {
    let dir = crate::config::data_dir().join(FONT_DIR);
    if let Err(err) = std::fs::create_dir_all(&dir) {
        eprintln!("yank: could not create the font folder: {err}");
        return;
    }
    for (name, bytes) in [(DM_SANS_FILE, DM_SANS_BYTES), (BRICOLAGE_FILE, BRICOLAGE_BYTES)] {
        let path = dir.join(name);
        let current = std::fs::metadata(&path).map(|meta| meta.len()).ok();
        if current != Some(bytes.len() as u64)
            && let Err(err) = std::fs::write(&path, bytes)
        {
            eprintln!("yank: could not write the font {name}: {err}");
            continue;
        }
        if let Err(err) = add_font_file(&path) {
            eprintln!("yank: could not load the font {name}: {err}");
        }
    }
}

fn register_icons() {
    let Some(display) = gdk::Display::default() else {
        return;
    };
    let root = crate::config::data_dir().join(ICON_DIR);
    let path = root.join(MARK_ICON_PATH);
    let current = std::fs::metadata(&path).map(|meta| meta.len()).ok();
    if current != Some(MARK_ICON_BYTES.len() as u64) {
        if let Some(parent) = path.parent()
            && let Err(err) = std::fs::create_dir_all(parent)
        {
            eprintln!("yank: could not create the icon folder: {err}");
            return;
        }
        if let Err(err) = std::fs::write(&path, MARK_ICON_BYTES) {
            eprintln!("yank: could not write the app icon: {err}");
            return;
        }
    }
    gtk4::IconTheme::for_display(&display).add_search_path(&root);
}

fn add_font_file(path: &Path) -> Result<(), String> {
    let file = CString::new(path.as_os_str().as_bytes()).map_err(|err| err.to_string())?;
    // SAFETY: `file` is a valid NUL-terminated string that outlives the call, and a null
    // config selects fontconfig's current configuration.
    let added = unsafe { FcConfigAppFontAddFile(std::ptr::null_mut(), file.as_ptr()) };
    if added == 0 {
        return Err("fontconfig refused the file".to_string());
    }
    Ok(())
}

fn install_css(is_dark: bool, animated: bool) {
    let Some(display) = gdk::Display::default() else {
        return;
    };
    let Palette {
        canvas,
        card,
        text,
        secondary,
        divider,
        fill,
        control_border,
        tint,
        danger,
        card_shadow,
        accent_text,
        toggle_track_on,
        toggle_knob_on,
    } = palette(is_dark);
    let transition_row = if animated {
        format!("background-color {}ms ease", motion::QUICK_MS)
    } else {
        "none".to_string()
    };

    let s_xxs = space::XXS;
    let s_xs = space::XS;
    let s_sm = space::SM;
    let s_md = space::MD;
    let s_lg = space::LG;
    let s_xl = space::XL;
    let r_block = radius::BLOCK;
    let r_identity = radius::IDENTITY;
    let r_card = radius::CARD;
    let r_inset = radius::INSET;
    let r_tile = radius::TILE;
    let r_key = radius::KEY;
    let r_swatch = radius::SWATCH;
    let r_pill = radius::PILL;
    let m_field = metrics::FIELD_HEIGHT;
    let m_row = metrics::ROW_HEIGHT;
    let m_settings_row = metrics::SETTINGS_ROW_HEIGHT;
    let m_button = metrics::BUTTON_HEIGHT;
    let m_tile = metrics::TILE_SIZE;
    let m_toggle_w = metrics::TOGGLE_WIDTH;
    let m_toggle_h = metrics::TOGGLE_HEIGHT;
    let m_knob = metrics::TOGGLE_KNOB;
    let m_key = metrics::KEY_SIZE;
    let m_block_inset = metrics::BLOCK_INSET;
    let m_toggle_margin = (m_toggle_h - m_knob) / 2;
    let t_small = type_scale::SMALL;
    let t_body = type_scale::BODY;
    let t_large = type_scale::LARGE;
    let t_heading = type_scale::HEADING;
    let f_sans = font::SANS;
    let f_display = font::DISPLAY;

    let css = format!(
        r#"
:root {{
  --accent-bg-color: {HIGHLIGHT};
  --accent-color: {accent_text};
  --accent-fg-color: {ON_HIGHLIGHT};
  --window-bg-color: {canvas};
  --window-fg-color: {text};
  --view-bg-color: {card};
  --view-fg-color: {text};
  --card-bg-color: {card};
  --card-fg-color: {text};
  --dialog-bg-color: {canvas};
  --dialog-fg-color: {text};
  --popover-bg-color: {card};
  --popover-fg-color: {text};
  --headerbar-bg-color: {canvas};
  --headerbar-fg-color: {text};
  --headerbar-backdrop-color: {canvas};
}}

window, dialog, popover, tooltip {{
  font-family: {f_sans};
  font-size: {t_body};
}}

window.yank-floating {{
  background-color: {card};
  border: 1px solid {divider};
  border-radius: {r_card}px;
  min-height: 0px;
}}

window.yank-floating.yank-launcher-window {{
  border-radius: {r_block}px;
}}

.yank-panel {{
  background-color: {card};
  border-radius: {r_block}px;
  padding: {s_md}px;
}}

.yank-search-bar {{
  background-color: {GROUND};
  color: {ON_GROUND};
  border-radius: {r_identity}px;
  min-height: {m_field}px;
  padding: 0 {s_md}px 0 {m_block_inset}px;
}}

.yank-search-bar:focus-within {{
  outline: 2px solid {HIGHLIGHT};
  outline-offset: -2px;
}}

.yank-search-bar > image {{
  color: {ON_GROUND};
  opacity: 0.8;
}}

entry.yank-search-entry {{
  background: transparent;
  color: {ON_GROUND};
  caret-color: {ON_GROUND};
  border: none;
  box-shadow: none;
  outline: none;
  font-size: {t_large};
  font-weight: 400;
  padding: 0;
  min-height: {m_tile}px;
}}

entry.yank-search-entry > text > placeholder {{
  color: {ON_GROUND_MUTED};
  opacity: 1;
}}

.yank-tile {{
  background-color: {HIGHLIGHT};
  color: {GROUND};
  border-radius: {r_tile}px;
  min-width: {m_tile}px;
  min-height: {m_tile}px;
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
  outline: 2px solid {HIGHLIGHT};
  outline-offset: 2px;
  border-radius: {r_key}px;
}}

.yank-section-title {{
  color: {secondary};
  font-size: {t_small};
  font-weight: 700;
  letter-spacing: 0.08em;
  padding: {s_lg}px {s_md}px {s_xxs}px {s_md}px;
}}

list.yank-list {{
  background: transparent;
  padding: {s_xs}px 0 0 0;
}}

list.yank-list > row {{
  border-radius: {r_pill}px;
  padding: 0 {s_lg}px;
  margin: 0;
  transition: {transition_row};
}}

list.yank-list > row.yank-launcher-row {{
  min-height: {m_row}px;
}}

list.yank-list > row.yank-marked {{
  background-color: {tint};
}}

list.yank-list > row:selected {{
  background-color: {HIGHLIGHT};
  color: {ON_HIGHLIGHT};
}}

list.yank-list > row:selected label.yank-row-secondary,
list.yank-list > row:selected image.yank-row-secondary {{
  color: {ON_HIGHLIGHT};
}}

list.yank-list > row:selected .yank-kbd {{
  background-color: {ON_HIGHLIGHT};
  color: {HIGHLIGHT};
}}

separator.yank-hint-rule {{
  background-color: {ON_HIGHLIGHT};
  opacity: 0.2;
  min-width: 1px;
  min-height: 20px;
}}

.yank-row-title {{
  font-size: {t_body};
}}

.yank-row-secondary {{
  color: {secondary};
  font-size: {t_small};
}}

.yank-inline-error {{
  color: {danger};
  font-size: {t_small};
}}

.yank-divider {{
  background-color: {divider};
  min-height: 1px;
  margin: {s_xs}px {s_md}px;
}}

.yank-footer {{
  min-height: 34px;
  padding: {s_xs}px {s_xl}px;
  border-top: 1px solid {divider};
  color: {secondary};
  font-size: {t_small};
}}

.yank-banner {{
  background-color: {fill};
  border-radius: {r_inset}px;
  min-height: 52px;
  margin: {s_xs}px 0 0 0;
  padding: 0 {s_xl}px;
  color: {secondary};
  font-size: {t_small};
}}

.yank-detail-header {{
  background-color: {GROUND};
  color: {ON_GROUND};
  border-radius: {r_identity}px;
  min-height: {m_field}px;
  padding: 0 {m_block_inset}px 0 {s_md}px;
}}

.yank-detail-header .yank-reader-meta {{
  color: {ON_GROUND_MUTED};
}}

.yank-detail-header button.yank-primary-btn {{
  background-color: {HIGHLIGHT};
  color: {ON_HIGHLIGHT};
}}

entry.yank-detail-title {{
  background: transparent;
  color: {ON_GROUND};
  caret-color: {ON_GROUND};
  border: none;
  box-shadow: none;
  outline: none;
  font-size: {t_large};
  font-weight: 400;
  padding: 0;
  min-height: {m_tile}px;
}}

.yank-note-text,
.yank-note-text text {{
  background: transparent;
  font-size: {t_body};
}}

.yank-reader-text {{
  font-size: {t_body};
  line-height: 1.55;
}}

.yank-reader-meta {{
  color: {secondary};
  font-size: {t_small};
}}

.yank-kbd {{
  background-color: {fill};
  color: {text};
  border-radius: {r_key}px;
  padding: 0 {s_sm}px;
  font-size: {t_small};
  font-weight: 700;
  min-width: {m_key}px;
  min-height: {m_key}px;
}}

.yank-swatch {{
  border-radius: {r_swatch}px;
  border: 1px solid {divider};
}}

.yank-code-mono {{
  font-family: monospace;
  font-size: {t_body};
  font-weight: 600;
  letter-spacing: 0.04em;
}}

.yank-action-popover contents {{
  padding: {s_sm}px;
  border-radius: {r_card}px;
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

.yank-sidebar {{
  background-color: {GROUND};
  color: {ON_GROUND};
  border-radius: {r_identity}px;
  margin: {s_md}px 0 {s_md}px {s_md}px;
  padding: 14px 10px;
}}

.yank-identity {{
  padding: 24px 6px 22px 6px;
}}

button.yank-menu-row {{
  background-color: transparent;
  color: {ON_GROUND};
  border-radius: {r_pill}px;
  min-height: {m_row}px;
  padding: 0 14px;
  box-shadow: none;
  font-size: {t_body};
  font-weight: 400;
}}

button.yank-menu-row:hover {{
  background-color: {WASH};
}}

button.yank-menu-row:checked {{
  background-color: {HIGHLIGHT};
  color: {ON_HIGHLIGHT};
  font-weight: 700;
}}

.yank-sidebar-footer {{
  color: rgba(242, 238, 230, 0.55);
  font-family: {f_display};
  font-size: {t_body};
  font-weight: 800;
  letter-spacing: -0.02em;
  padding: 0 14px 6px 14px;
}}

.yank-page-title {{
  font-family: {f_display};
  font-size: {t_heading};
  font-weight: 800;
  letter-spacing: -0.02em;
  padding: 0 32px 0 32px;
}}

.yank-identity-name {{
  color: {ON_GROUND};
  font-family: {f_display};
  font-size: {t_heading};
  font-weight: 800;
  letter-spacing: -0.03em;
}}

.yank-identity-word {{
  color: {HIGHLIGHT};
  font-size: {t_small};
  font-weight: 700;
}}

button.yank-primary-btn {{
  background-color: {text};
  color: {canvas};
  font-weight: 700;
  border-radius: {r_pill}px;
  min-height: {m_button}px;
  padding: 0 {m_block_inset}px;
}}

button.yank-hold-btn {{
  background-color: {HIGHLIGHT};
  color: {ON_HIGHLIGHT};
  padding: 0;
  min-width: 128px;
}}

list.boxed-list,
list.boxed-list-separate {{
  background-color: {card};
  border-radius: {r_card}px;
  box-shadow: {card_shadow};
}}

list.boxed-list > row {{
  min-height: {m_settings_row}px;
}}

list.boxed-list > row.expander {{
  min-height: 0;
}}

switch {{
  background-color: {fill};
  box-shadow: inset 0 0 0 1px {control_border};
  min-width: {m_toggle_w}px;
  min-height: {m_toggle_h}px;
}}

switch:checked {{
  background-color: {toggle_track_on};
  box-shadow: none;
}}

switch > slider {{
  background-color: {card};
  box-shadow: {KNOB_SHADOW};
  min-width: {m_knob}px;
  min-height: {m_knob}px;
  margin: {m_toggle_margin}px;
}}

switch:checked > slider {{
  background-color: {toggle_knob_on};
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

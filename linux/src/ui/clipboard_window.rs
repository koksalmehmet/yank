// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::app::AppContext;
use crate::commands::CommandId;
use crate::source_watch::PasteTarget;
use crate::storage::{ClipItem, ClipKind, SnippetItem, format_compact_age, now_millis};
use crate::sync::models::ShareExpiryChoice;
use crate::ui::{
    brand_glyph_widget, clamped_window_width, color_swatch_widget, flash_key_caps,
    focused_widget_is_button, key_cap_group,
};
use gtk4::gdk;
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

const PANEL_WIDTH: i32 = 420;
const PANEL_HEIGHT_COMPACT: i32 = 430;
const PANEL_HEIGHT_TALL: i32 = 620;
const PREVIEW_WIDTH: i32 = 300;
const TOAST_TIMEOUT_SECONDS: u32 = 4;
const UNDO_TOAST_TIMEOUT_SECONDS: u32 = 10;
const UNDO_WINDOW_MS: i64 = 10_000;
const PASTE_DELAY_MS: u64 = 80;
const CLIP_PAGE_SIZE: usize = 100;

#[derive(Default)]
struct PendingClipUndo {
    clips: Vec<ClipItem>,
    timer: Option<glib::SourceId>,
    toast: Option<adw::Toast>,
}

#[derive(Clone, Copy)]
enum RowTarget {
    Divider,
    Clip(usize),
    LoadMore,
}

#[derive(Clone)]
pub struct ClipboardWindow {
    window: adw::ApplicationWindow,
    toast_overlay: adw::ToastOverlay,
    filter_entry: gtk4::Entry,
    preview_btn: gtk4::ToggleButton,
    stack: gtk4::Stack,
    empty_page: adw::StatusPage,
    list_box: gtk4::ListBox,
    scrolled: gtk4::ScrolledWindow,
    footer: gtk4::Box,
    paste_lbl: gtk4::Label,
    preview_box: gtk4::Box,
    preview_title: gtk4::Label,
    preview_meta: gtk4::Label,
    preview_text: gtk4::TextView,
    preview_picture: gtk4::Picture,
    paste_caps: gtk4::Box,
    actions_caps: gtk4::Box,
    active_popover: Rc<RefCell<Option<gtk4::Popover>>>,
    preview_open: Rc<Cell<bool>>,
    tall_mode: Rc<Cell<bool>>,
    loaded_limit: Rc<Cell<usize>>,
    has_more: Rc<Cell<bool>>,
    visible_clips: Rc<RefCell<Vec<ClipItem>>>,
    row_targets: Rc<RefCell<Vec<RowTarget>>>,
    pending_undo: Rc<RefCell<PendingClipUndo>>,
    paste_target: Rc<RefCell<Option<PasteTarget>>>,
    ctx: AppContext,
}

impl ClipboardWindow {
    pub fn new(app: &adw::Application, ctx: AppContext) -> Self {
        let panel_width = clamped_window_width(PANEL_WIDTH);
        let window = adw::ApplicationWindow::builder()
            .application(app)
            .title("Clipboard History")
            .decorated(false)
            .resizable(true)
            .default_width(panel_width)
            .hide_on_close(true)
            .build();
        window.add_css_class("yank-floating");

        let toast_overlay = adw::ToastOverlay::new();

        let outer = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);

        let panel = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        panel.add_css_class("yank-clipboard-panel");
        panel.set_width_request(panel_width);
        panel.set_hexpand(true);

        let filter_bar = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
        filter_bar.add_css_class("yank-filter-bar");
        filter_bar.append(&brand_glyph_widget(18));

        let filter_entry = gtk4::Entry::builder()
            .placeholder_text("Filter")
            .hexpand(true)
            .has_frame(false)
            .build();
        filter_entry.add_css_class("yank-filter-entry");
        filter_bar.append(&filter_entry);

        let preview_btn = gtk4::ToggleButton::new();
        preview_btn.set_icon_name("sidebar-show-right-symbolic");
        preview_btn.add_css_class("flat");
        preview_btn.set_tooltip_text(Some("Preview (Space)"));
        preview_btn.update_property(&[gtk4::accessible::Property::Label("Preview")]);
        filter_bar.append(&preview_btn);

        let prefs_btn = gtk4::Button::from_icon_name("emblem-system-symbolic");
        prefs_btn.add_css_class("flat");
        prefs_btn.set_tooltip_text(Some("Preferences (Ctrl+,)"));
        prefs_btn.update_property(&[gtk4::accessible::Property::Label("Preferences")]);
        let ctx_prefs = ctx.clone();
        prefs_btn.connect_clicked(move |_| ctx_prefs.run_command(CommandId::OpenPreferences));
        filter_bar.append(&prefs_btn);

        panel.append(&filter_bar);

        let stack = gtk4::Stack::new();
        let list_box = gtk4::ListBox::new();
        list_box.add_css_class("yank-list");
        list_box.set_selection_mode(gtk4::SelectionMode::Single);
        list_box.set_activate_on_single_click(false);

        let scrolled = gtk4::ScrolledWindow::builder()
            .hscrollbar_policy(gtk4::PolicyType::Never)
            .vscrollbar_policy(gtk4::PolicyType::Automatic)
            .min_content_height(320)
            .max_content_height(PANEL_HEIGHT_COMPACT)
            .vexpand(true)
            .child(&list_box)
            .build();

        let empty_page = adw::StatusPage::builder()
            .icon_name("edit-paste-symbolic")
            .title("No clips yet")
            .description("Copy anything to see it here.")
            .build();

        stack.add_named(&scrolled, Some("list"));
        stack.add_named(&empty_page, Some("empty"));
        panel.append(&stack);

        let footer = gtk4::Box::new(gtk4::Orientation::Horizontal, 12);
        footer.add_css_class("yank-footer");
        let spacer = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
        spacer.set_hexpand(true);
        footer.append(&spacer);

        let paste_box = gtk4::Box::new(gtk4::Orientation::Horizontal, 6);
        let paste_lbl = gtk4::Label::new(Some(if ctx.clipboard.can_auto_paste() {
            "Paste"
        } else {
            "Copy"
        }));
        let paste_caps = key_cap_group(&["Enter"]);
        paste_box.append(&paste_lbl);
        paste_box.append(&paste_caps);
        footer.append(&paste_box);

        let actions_box = gtk4::Box::new(gtk4::Orientation::Horizontal, 6);
        let actions_lbl = gtk4::Label::new(Some("Actions"));
        let actions_caps = key_cap_group(&["Ctrl", "K"]);
        actions_box.append(&actions_lbl);
        actions_box.append(&actions_caps);
        footer.append(&actions_box);

        panel.append(&footer);
        outer.append(&panel);

        let preview_box = gtk4::Box::new(gtk4::Orientation::Vertical, 8);
        preview_box.add_css_class("yank-preview-pane");
        preview_box.set_width_request(PREVIEW_WIDTH);
        preview_box.set_visible(false);

        let preview_title = gtk4::Label::new(None);
        preview_title.add_css_class("heading");
        preview_title.set_xalign(0.0);
        preview_title.set_wrap(true);
        preview_box.append(&preview_title);

        let preview_text = gtk4::TextView::builder()
            .editable(false)
            .cursor_visible(false)
            .wrap_mode(gtk4::WrapMode::WordChar)
            .vexpand(true)
            .build();
        let preview_scroll = gtk4::ScrolledWindow::builder()
            .hscrollbar_policy(gtk4::PolicyType::Never)
            .vscrollbar_policy(gtk4::PolicyType::Automatic)
            .vexpand(true)
            .child(&preview_text)
            .build();
        preview_box.append(&preview_scroll);

        let preview_picture = gtk4::Picture::new();
        preview_picture.set_can_shrink(true);
        preview_picture.set_visible(false);
        preview_box.append(&preview_picture);

        let preview_meta = gtk4::Label::new(None);
        preview_meta.add_css_class("yank-row-secondary");
        preview_meta.set_xalign(0.0);
        preview_box.append(&preview_meta);

        outer.append(&preview_box);

        toast_overlay.set_child(Some(&outer));
        window.set_content(Some(&toast_overlay));

        let cb_win = Self {
            window,
            toast_overlay,
            filter_entry,
            preview_btn,
            stack,
            empty_page,
            list_box,
            scrolled,
            footer,
            paste_lbl,
            preview_box,
            preview_title,
            preview_meta,
            preview_text,
            preview_picture,
            paste_caps,
            actions_caps,
            active_popover: Rc::new(RefCell::new(None)),
            preview_open: Rc::new(Cell::new(false)),
            tall_mode: Rc::new(Cell::new(false)),
            loaded_limit: Rc::new(Cell::new(CLIP_PAGE_SIZE)),
            has_more: Rc::new(Cell::new(false)),
            visible_clips: Rc::new(RefCell::new(Vec::new())),
            row_targets: Rc::new(RefCell::new(Vec::new())),
            pending_undo: Rc::new(RefCell::new(PendingClipUndo::default())),
            paste_target: Rc::new(RefCell::new(None)),
            ctx,
        };
        cb_win.wire_events();
        cb_win
    }

    pub fn widget(&self) -> &adw::ApplicationWindow {
        &self.window
    }

    pub fn show(&self) {
        self.close_popover();
        self.loaded_limit.set(CLIP_PAGE_SIZE);
        let can_paste = self.ctx.clipboard.can_auto_paste();
        if !self.window.is_visible() {
            let target = if can_paste {
                self.ctx.clipboard.active_paste_target()
            } else {
                None
            };
            *self.paste_target.borrow_mut() = target;
        }
        self.paste_lbl.set_text(if can_paste {
            "Paste"
        } else {
            "Copy"
        });
        self.ctx.capture_clipboard_now();
        self.refresh();
        self.window.present();
        self.filter_entry.grab_focus();
    }

    pub fn toggle(&self) {
        if self.window.is_visible() {
            self.window.set_visible(false);
        } else {
            self.show();
        }
    }

    pub fn show_toast(&self, title: &str, undo_action: Option<Box<dyn Fn()>>) {
        let toast = adw::Toast::new(title);
        toast.set_timeout(if undo_action.is_some() {
            UNDO_TOAST_TIMEOUT_SECONDS
        } else {
            TOAST_TIMEOUT_SECONDS
        });
        if let Some(cb) = undo_action {
            toast.set_button_label(Some("Undo"));
            toast.connect_button_clicked(move |_| cb());
        }
        self.toast_overlay.add_toast(toast);
    }

    pub fn invalidate_pending_undo(&self) {
        let (timer, toast) = {
            let mut state = self.pending_undo.borrow_mut();
            state.clips.clear();
            (state.timer.take(), state.toast.take())
        };
        if let Some(src) = timer {
            src.remove();
        }
        if let Some(t) = toast {
            t.dismiss();
        }
    }

    pub fn commit_pending_undo(&self) {
        let (ids, timer, toast) = {
            let mut state = self.pending_undo.borrow_mut();
            let ids: Vec<String> = state.clips.drain(..).map(|c| c.id).collect();
            (ids, state.timer.take(), state.toast.take())
        };
        if let Some(src) = timer {
            src.remove();
        }
        if let Some(t) = toast {
            t.dismiss();
        }
        if !ids.is_empty() {
            let active_scope = self.ctx.active_sync_scope();
            match self
                .ctx
                .storage
                .borrow()
                .commit_deleted_clips(&ids, active_scope.as_deref())
            {
                Ok(()) => self.ctx.wake_sync(),
                Err(err) => eprintln!("yank: could not finalize deleted clips: {err}"),
            }
        }
    }

    pub fn refresh(&self) {
        self.refresh_with_selection(None);
    }

    fn refresh_with_selection(&self, preserve_row_index: Option<i32>) {
        self.close_popover();
        let raw_filter = self.filter_entry.text().to_string();
        let trimmed_filter = raw_filter.trim();
        let limit = self.loaded_limit.get().max(CLIP_PAGE_SIZE);
        let (filtered, has_more) = self
            .ctx
            .storage
            .borrow()
            .search_live_clips(&raw_filter, limit, 0)
            .unwrap_or_else(|_| (Vec::new(), false));
        self.has_more.set(has_more);

        while let Some(child) = self.list_box.first_child() {
            self.list_box.remove(&child);
        }

        if filtered.is_empty() {
            if trimmed_filter.is_empty() {
                self.empty_page.set_icon_name(Some("edit-paste-symbolic"));
                self.empty_page.set_title("No clips yet");
                self.empty_page
                    .set_description(Some("Copy anything to see it here."));
            } else {
                self.empty_page.set_icon_name(Some("system-search-symbolic"));
                self.empty_page.set_title("No matching clips");
                self.empty_page
                    .set_description(Some(&format!("No clips match “{trimmed_filter}”.")));
            }
            self.stack.set_visible_child_name("empty");
            self.footer.set_visible(false);
            *self.visible_clips.borrow_mut() = Vec::new();
            *self.row_targets.borrow_mut() = Vec::new();
            self.preview_box.set_visible(false);
            return;
        }

        self.stack.set_visible_child_name("list");
        self.footer.set_visible(true);

        let mut targets: Vec<RowTarget> = Vec::new();
        let mut saw_pinned = false;
        let mut inserted_divider = false;
        let mut first_selectable: Option<gtk4::ListBoxRow> = None;

        for (idx, clip) in filtered.iter().enumerate() {
            if clip.pinned {
                saw_pinned = true;
            } else if saw_pinned && !inserted_divider {
                let div_row = gtk4::ListBoxRow::new();
                div_row.set_selectable(false);
                div_row.set_activatable(false);
                let div = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
                div.add_css_class("yank-divider");
                div_row.set_child(Some(&div));
                self.list_box.append(&div_row);
                targets.push(RowTarget::Divider);
                inserted_divider = true;
            }

            let shortcut_num = (idx < 9).then_some(idx + 1);
            let row = build_clip_row(clip, shortcut_num);
            if first_selectable.is_none() {
                first_selectable = Some(row.clone());
            }
            self.list_box.append(&row);
            targets.push(RowTarget::Clip(idx));
        }

        if has_more {
            let more_row = gtk4::ListBoxRow::new();
            more_row.add_css_class("yank-clip-row");
            let lbl = gtk4::Label::new(Some("Load more clips…"));
            lbl.add_css_class("yank-row-secondary");
            lbl.set_halign(gtk4::Align::Center);
            lbl.set_margin_top(6);
            lbl.set_margin_bottom(6);
            more_row.set_child(Some(&lbl));
            self.list_box.append(&more_row);
            targets.push(RowTarget::LoadMore);
        }

        *self.visible_clips.borrow_mut() = filtered;
        *self.row_targets.borrow_mut() = targets;

        let restored = preserve_row_index
            .and_then(|idx| self.list_box.row_at_index(idx))
            .filter(|row| row.is_selectable());
        if let Some(row) = restored.or(first_selectable) {
            self.list_box.select_row(Some(&row));
        }
        self.update_preview();
    }

    fn load_more_clips(&self) {
        if !self.has_more.get() {
            return;
        }
        let prev_row = self.list_box.selected_row().map(|r| r.index());
        let next_limit = self.loaded_limit.get().saturating_add(CLIP_PAGE_SIZE);
        self.loaded_limit.set(next_limit);
        self.refresh_with_selection(prev_row);
    }

    fn wire_events(&self) {
        let this = self.clone();
        self.window.connect_is_active_notify(move |w| {
            if w.is_active() {
                this.ctx.capture_clipboard_now();
                this.refresh();
            }
        });

        let this = self.clone();
        self.preview_btn.connect_toggled(move |btn| {
            let open = btn.is_active();
            if this.preview_open.get() != open {
                this.set_preview_open(open);
            }
        });

        let this = self.clone();
        self.filter_entry.connect_changed(move |_| {
            this.loaded_limit.set(CLIP_PAGE_SIZE);
            this.refresh();
        });

        let this = self.clone();
        self.scrolled.vadjustment().connect_value_changed(move |adj| {
            if this.has_more.get() && adj.upper() > adj.page_size() {
                let remaining = adj.upper() - (adj.value() + adj.page_size());
                if remaining < 48.0 {
                    let prev_val = adj.value();
                    this.load_more_clips();
                    this.scrolled.vadjustment().set_value(prev_val);
                }
            }
        });

        let this = self.clone();
        self.list_box.connect_row_selected(move |_, _| {
            this.update_preview();
        });

        let this = self.clone();
        self.list_box.connect_row_activated(move |_, row| {
            let idx = row.index();
            if idx >= 0
                && let Some(target) = this.row_targets.borrow().get(idx as usize).copied()
            {
                match target {
                    RowTarget::Clip(clip_idx) => this.paste_clip_index(clip_idx),
                    RowTarget::LoadMore => this.load_more_clips(),
                    RowTarget::Divider => {}
                }
            }
        });

        let key_ctrl = gtk4::EventControllerKey::new();
        key_ctrl.set_propagation_phase(gtk4::PropagationPhase::Capture);
        let this = self.clone();
        key_ctrl.connect_key_pressed(move |_, key, _code, state| {
            let ctrl = state.contains(gdk::ModifierType::CONTROL_MASK);
            let shift = state.contains(gdk::ModifierType::SHIFT_MASK);

            if key == gdk::Key::Escape {
                if this.active_popover.borrow().is_some() {
                    this.close_popover();
                    this.filter_entry.grab_focus();
                } else if this.preview_open.get() {
                    this.set_preview_open(false);
                } else if !this.filter_entry.text().is_empty() {
                    this.filter_entry.set_text("");
                } else {
                    this.window.set_visible(false);
                }
                return glib::Propagation::Stop;
            }

            if ctrl && (key == gdk::Key::k || key == gdk::Key::K) {
                flash_key_caps(&this.actions_caps);
                this.open_actions_popover();
                return glib::Propagation::Stop;
            }

            if ctrl && key == gdk::Key::comma {
                this.ctx.run_command(CommandId::OpenPreferences);
                return glib::Propagation::Stop;
            }

            if ctrl && (key == gdk::Key::o || key == gdk::Key::O) {
                let next = !this.tall_mode.get();
                this.tall_mode.set(next);
                this.scrolled.set_max_content_height(if next {
                    PANEL_HEIGHT_TALL
                } else {
                    PANEL_HEIGHT_COMPACT
                });
                return glib::Propagation::Stop;
            }

            if ctrl && (key == gdk::Key::p || key == gdk::Key::P) {
                if let Some(idx) = this.selected_clip_index() {
                    this.toggle_pin(idx);
                }
                return glib::Propagation::Stop;
            }

            if ctrl
                && !shift
                && (key == gdk::Key::z || key == gdk::Key::Z)
                && !this.pending_undo.borrow().clips.is_empty()
                && this.filter_entry.text().is_empty()
            {
                this.undo_pending_deletions();
                return glib::Propagation::Stop;
            }

            if ctrl
                && let Some(num) = digit_from_key(key)
                && let Some(idx) = this.clip_index_for_number(num)
            {
                if shift {
                    this.copy_clip_plain_index(idx);
                } else {
                    this.paste_clip_index(idx);
                }
                return glib::Propagation::Stop;
            }

            if this.active_popover.borrow().is_some() {
                return glib::Propagation::Proceed;
            }

            match key {
                gdk::Key::Down => {
                    this.move_selection(1);
                    glib::Propagation::Stop
                }
                gdk::Key::Up => {
                    this.move_selection(-1);
                    glib::Propagation::Stop
                }
                gdk::Key::Right => {
                    if this.filter_entry.text().is_empty() {
                        this.set_preview_open(true);
                        glib::Propagation::Stop
                    } else {
                        glib::Propagation::Proceed
                    }
                }
                gdk::Key::Left => {
                    if this.preview_open.get() {
                        this.set_preview_open(false);
                        glib::Propagation::Stop
                    } else {
                        glib::Propagation::Proceed
                    }
                }
                gdk::Key::space
                    if !focused_widget_is_button(&this.window)
                        && this.filter_entry.text().is_empty() =>
                {
                    this.set_preview_open(!this.preview_open.get());
                    glib::Propagation::Stop
                }
                gdk::Key::Delete | gdk::Key::BackSpace => {
                    // Never hijack editing keys while the user is editing text in the filter entry.
                    // In GTK4, gtk4::Entry delegates focus to its internal gtk4::Text child.
                    let entry_focused = this.filter_entry.has_focus()
                        || this
                            .filter_entry
                            .delegate()
                            .is_some_and(|d| d.has_focus())
                        || gtk4::prelude::GtkWindowExt::focus(&this.window).is_some_and(|w| {
                            w == *this.filter_entry.upcast_ref::<gtk4::Widget>()
                                || w.is_ancestor(&this.filter_entry)
                        });
                    let entry_empty = this.filter_entry.text().is_empty();
                    let deliberate_delete = (shift && key == gdk::Key::Delete)
                        || (ctrl && entry_empty && key == gdk::Key::BackSpace)
                        || (!entry_focused && key == gdk::Key::Delete);
                    if deliberate_delete && let Some(idx) = this.selected_clip_index() {
                        this.delete_clip_with_undo(idx);
                        return glib::Propagation::Stop;
                    }
                    glib::Propagation::Proceed
                }
                gdk::Key::Return | gdk::Key::KP_Enter => {
                    if focused_widget_is_button(&this.window) {
                        return glib::Propagation::Proceed;
                    }
                    flash_key_caps(&this.paste_caps);
                    if let Some(target) = this.selected_row_target() {
                        match target {
                            RowTarget::Clip(idx) => {
                                if shift {
                                    this.copy_clip_plain_index(idx);
                                } else {
                                    this.paste_clip_index(idx);
                                }
                            }
                            RowTarget::LoadMore => this.load_more_clips(),
                            RowTarget::Divider => {}
                        }
                    }
                    glib::Propagation::Stop
                }
                _ => glib::Propagation::Proceed,
            }
        });
        self.window.add_controller(key_ctrl);
    }

    fn set_preview_open(&self, open: bool) {
        self.preview_open.set(open);
        if self.preview_btn.is_active() != open {
            self.preview_btn.set_active(open);
        }
        self.preview_box.set_visible(open);
        self.update_preview();
    }

    fn update_preview(&self) {
        if !self.preview_open.get() {
            return;
        }
        let Some(idx) = self.selected_clip_index() else {
            return;
        };
        let Some(clip) = self.visible_clips.borrow().get(idx).cloned() else {
            return;
        };
        self.preview_title.set_text(&clip.display_title());
        let age = format_compact_age(clip.timestamp_ms);
        let meta = match &clip.source_app {
            Some(app) => format!("Copied from {app} · {age}"),
            None => format!("Copied · {age}"),
        };
        self.preview_meta.set_text(&meta);

        if clip.kind == ClipKind::Image {
            self.preview_text.set_visible(false);
            let full = self.full_image_clip(&clip);
            if let Some(bytes) = full.as_ref().and_then(|item| item.image_bytes.as_ref()) {
                let gbytes = glib::Bytes::from(bytes);
                if let Ok(texture) = gdk::Texture::from_bytes(&gbytes) {
                    self.preview_picture.set_paintable(Some(&texture));
                    self.preview_picture.set_visible(true);
                    return;
                }
            }
            self.preview_picture.set_visible(false);
        } else {
            self.preview_picture.set_visible(false);
            self.preview_text.set_visible(true);
            self.preview_text
                .buffer()
                .set_text(clip.text_content.as_deref().unwrap_or(""));
        }
    }

    fn selected_row_target(&self) -> Option<RowTarget> {
        let row = self.list_box.selected_row()?;
        let idx = row.index();
        if idx < 0 {
            return None;
        }
        self.row_targets.borrow().get(idx as usize).copied()
    }

    fn selected_clip_index(&self) -> Option<usize> {
        match self.selected_row_target()? {
            RowTarget::Clip(idx) => Some(idx),
            RowTarget::Divider | RowTarget::LoadMore => None,
        }
    }

    fn clip_index_for_number(&self, number: usize) -> Option<usize> {
        let len = self.visible_clips.borrow().len();
        (number >= 1 && number <= len).then_some(number - 1)
    }

    fn move_selection(&self, delta: i32) {
        let map = self.row_targets.borrow();
        let selectable: Vec<usize> = map
            .iter()
            .enumerate()
            .filter_map(|(r, target)| match target {
                RowTarget::Divider => None,
                RowTarget::Clip(_) | RowTarget::LoadMore => Some(r),
            })
            .collect();
        if selectable.is_empty() {
            return;
        }
        let current_row = self
            .list_box
            .selected_row()
            .map(|r| r.index().max(0) as usize);
        let next_pos = match current_row.and_then(|cr| selectable.iter().position(|&r| r == cr)) {
            Some(pos) => {
                let len = selectable.len() as i32;
                ((pos as i32 + delta).rem_euclid(len)) as usize
            }
            None => 0,
        };
        if let Some(row) = self.list_box.row_at_index(selectable[next_pos] as i32) {
            self.list_box.select_row(Some(&row));
        }
    }

    fn full_image_clip(&self, clip: &ClipItem) -> Option<ClipItem> {
        if clip.kind != ClipKind::Image || clip.image_bytes.is_some() {
            return Some(clip.clone());
        }
        match self.ctx.storage.borrow().get_clip(&clip.id) {
            Ok(Some(full)) => Some(full),
            Ok(None) => {
                self.show_toast("That clip is no longer in history", None);
                None
            }
            Err(err) => {
                self.show_toast(&format!("Could not load image: {err}"), None);
                None
            }
        }
    }

    fn paste_clip_index(&self, clip_idx: usize) {
        let Some(listed) = self.visible_clips.borrow().get(clip_idx).cloned() else {
            return;
        };
        let Some(clip) = self.full_image_clip(&listed) else {
            return;
        };
        let plain = self.ctx.settings.borrow().paste_plain_by_default;
        if !self.ctx.clipboard.copy_clip(&clip, plain) {
            self.show_toast("Could not copy clip", None);
            return;
        }
        if self.ctx.clipboard.can_auto_paste() {
            let expected_target = self.paste_target.borrow_mut().take();
            if expected_target.is_none() {
                let msg = if plain {
                    "Copied as plain text — press Ctrl+V"
                } else {
                    "Copied — press Ctrl+V"
                };
                self.show_toast(msg, None);
                return;
            }
            self.window.set_visible(false);
            let ctx = self.ctx.clone();
            glib::timeout_add_local_once(Duration::from_millis(PASTE_DELAY_MS), move || {
                if !ctx.clipboard.send_paste_keystroke(expected_target.as_ref()) {
                    let note = gtk4::gio::Notification::new("Yank");
                    note.set_body(Some("Copied — press Ctrl+V"));
                    ctx.app.send_notification(Some("paste-fallback"), &note);
                }
            });
        } else {
            let msg = if plain {
                "Copied as plain text — press Ctrl+V"
            } else {
                "Copied — press Ctrl+V"
            };
            self.show_toast(msg, None);
        }
    }

    fn copy_clip_plain_index(&self, clip_idx: usize) {
        let Some(listed) = self.visible_clips.borrow().get(clip_idx).cloned() else {
            return;
        };
        if listed.kind == ClipKind::Image {
            return;
        }
        if self.ctx.clipboard.copy_clip(&listed, true) {
            self.show_toast("Copied as plain text", None);
        } else {
            self.show_toast("Could not copy clip", None);
        }
    }

    fn toggle_pin(&self, clip_idx: usize) {
        let Some(clip) = self.visible_clips.borrow().get(clip_idx).cloned() else {
            return;
        };
        let next = !clip.pinned;
        if let Err(err) = self.ctx.storage.borrow().set_clip_pinned(&clip.id, next) {
            self.show_toast(&format!("Could not update clip: {err}"), None);
            return;
        }
        self.ctx.wake_sync();
        self.ctx.schedule_next_prune();
        self.refresh();
        self.show_toast(if next { "Pinned" } else { "Unpinned" }, None);
    }

    fn undo_pending_deletions(&self) {
        let (snapshots, timer, toast) = {
            let mut state = self.pending_undo.borrow_mut();
            let snapshots: Vec<ClipItem> = state.clips.drain(..).collect();
            (snapshots, state.timer.take(), state.toast.take())
        };
        if let Some(src) = timer {
            src.remove();
        }
        if let Some(t) = toast {
            t.dismiss();
        }
        if snapshots.is_empty() {
            return;
        }
        match self.ctx.storage.borrow().restore_clips(&snapshots) {
            Ok(restored) if restored > 0 => {
                self.ctx.wake_sync();
                self.ctx.schedule_next_prune();
                self.refresh();
            }
            Ok(_) => {}
            Err(err) => {
                eprintln!("yank: undo delete failed: {err}");
                self.show_toast(&format!("Could not restore clip: {err}"), None);
            }
        }
    }

    fn delete_clip_with_undo(&self, clip_idx: usize) {
        let Some(listed) = self.visible_clips.borrow().get(clip_idx).cloned() else {
            return;
        };
        let clip = match self.ctx.storage.borrow().get_clip(&listed.id) {
            Ok(Some(full)) if !full.is_deleted() => full,
            Ok(_) => {
                self.refresh();
                return;
            }
            Err(err) => {
                eprintln!("yank: could not load clip before deleting: {err}");
                self.show_toast(&format!("Could not delete clip: {err}"), None);
                return;
            }
        };
        let now = now_millis();
        let undo_until = now.saturating_add(UNDO_WINDOW_MS);
        if let Err(err) = self
            .ctx
            .storage
            .borrow()
            .mark_clip_deleted(&clip.id, now, undo_until)
        {
            eprintln!("yank: could not delete clip: {err}");
            self.show_toast(&format!("Could not delete clip: {err}"), None);
            return;
        }

        let batch_ids: Vec<String> = {
            let mut state = self.pending_undo.borrow_mut();
            if let Some(pos) = state.clips.iter().position(|c| c.id == clip.id) {
                state.clips[pos] = clip;
            } else {
                state.clips.push(clip);
            }
            state.clips.iter().map(|c| c.id.clone()).collect()
        };
        if batch_ids.len() > 1
            && let Err(err) = self
                .ctx
                .storage
                .borrow()
                .extend_clip_undo_window(&batch_ids, undo_until)
        {
            eprintln!("yank: could not extend clip undo window: {err}");
        }

        self.refresh();

        let title = if batch_ids.len() == 1 {
            "Clip deleted".to_string()
        } else {
            format!("{} clips deleted", batch_ids.len())
        };

        let prev_timer = self.pending_undo.borrow_mut().timer.take();
        if let Some(src) = prev_timer {
            src.remove();
        }

        let this_exp = self.clone();
        let new_timer = glib::timeout_add_local_once(
            Duration::from_secs(u64::from(UNDO_TOAST_TIMEOUT_SECONDS)),
            move || {
                this_exp.commit_pending_undo();
            },
        );
        self.pending_undo.borrow_mut().timer = Some(new_timer);

        let existing_toast = self.pending_undo.borrow().toast.clone();
        if let Some(toast) = existing_toast {
            toast.set_title(&title);
        } else {
            let toast = adw::Toast::new(&title);
            toast.set_timeout(0);
            toast.set_priority(adw::ToastPriority::High);
            toast.set_button_label(Some("Undo"));
            {
                let this_undo = self.clone();
                toast.connect_button_clicked(move |_| {
                    this_undo.undo_pending_deletions();
                });
            }
            {
                let pending_ref = self.pending_undo.clone();
                toast.connect_dismissed(move |dismissed| {
                    let mut state = pending_ref.borrow_mut();
                    if state.toast.as_ref() == Some(dismissed) {
                        state.toast = None;
                    }
                });
            }
            self.pending_undo.borrow_mut().toast = Some(toast.clone());
            self.toast_overlay.add_toast(toast);
        }
    }

    fn close_popover(&self) {
        let pop = self.active_popover.borrow_mut().take();
        if let Some(pop) = pop {
            pop.popdown();
            if pop.parent().is_some() {
                pop.unparent();
            }
        }
    }

    pub fn open_actions_popover(&self) {
        self.close_popover();
        let Some(row) = self.list_box.selected_row() else {
            return;
        };
        let Some(clip_idx) = self.selected_clip_index() else {
            return;
        };
        let Some(clip) = self.visible_clips.borrow().get(clip_idx).cloned() else {
            return;
        };

        let popover = gtk4::Popover::new();
        popover.add_css_class("yank-action-popover");
        popover.set_has_arrow(false);
        popover.set_position(gtk4::PositionType::Bottom);
        popover.set_parent(&row);

        let container = gtk4::Box::new(gtk4::Orientation::Vertical, 6);
        container.set_width_request(260);

        let list = gtk4::ListBox::new();
        list.add_css_class("yank-list");
        list.set_selection_mode(gtk4::SelectionMode::Single);

        type ClipActionEntry = (&'static str, String, &'static [&'static str], bool, Box<dyn Fn()>);
        let mut actions: Vec<ClipActionEntry> = Vec::new();

        {
            let this = self.clone();
            let primary_label = if self.ctx.clipboard.can_auto_paste() {
                "Paste"
            } else {
                "Copy"
            };
            actions.push((
                "edit-copy-symbolic",
                primary_label.to_string(),
                &["Enter"],
                false,
                Box::new(move || {
                    this.close_popover();
                    this.paste_clip_index(clip_idx);
                }),
            ));
        }

        if clip.kind != ClipKind::Image {
            let this = self.clone();
            actions.push((
                "text-x-generic-symbolic",
                "Copy as plain text".to_string(),
                &["Shift", "Enter"],
                false,
                Box::new(move || {
                    this.close_popover();
                    this.copy_clip_plain_index(clip_idx);
                }),
            ));
        }

        {
            let this = self.clone();
            actions.push((
                "view-pin-symbolic",
                if clip.pinned { "Unpin" } else { "Pin" }.to_string(),
                &["Ctrl", "P"],
                false,
                Box::new(move || {
                    this.close_popover();
                    this.toggle_pin(clip_idx);
                }),
            ));
        }

        if let Some(text) = clip.text_content.clone() {
            let this = self.clone();
            let title = clip.display_title();
            actions.push((
                "document-save-symbolic",
                "Save as snippet".to_string(),
                &[],
                false,
                Box::new(move || {
                    let snippet = SnippetItem::new(title.clone(), None, text.clone());
                    if let Err(err) = this.ctx.storage.borrow().upsert_snippet(&snippet) {
                        this.show_toast(&format!("Could not save snippet: {err}"), None);
                    } else {
                        this.ctx.wake_sync();
                        this.show_toast("Saved as snippet", None);
                    }
                    this.close_popover();
                }),
            ));
        }

        if self.ctx.has_active_sync() {
            for choice in [
                ShareExpiryChoice::OneView,
                ShareExpiryChoice::OneDay,
                ShareExpiryChoice::SevenDays,
            ] {
                let this = self.clone();
                let clip_share = clip.clone();
                actions.push((
                    "emblem-shared-symbolic",
                    format!("Share link ({})", choice.label()),
                    &[],
                    false,
                    Box::new(move || {
                        this.close_popover();
                        this.ctx.create_share_link_for_clip(clip_share.clone(), choice);
                    }),
                ));
            }
        }

        {
            let this = self.clone();
            actions.push((
                "user-trash-symbolic",
                "Delete".to_string(),
                &["Shift", "Del"],
                true,
                Box::new(move || {
                    this.close_popover();
                    this.delete_clip_with_undo(clip_idx);
                }),
            ));
        }

        let callbacks: Rc<Vec<Box<dyn Fn()>>> = Rc::new(
            actions
                .into_iter()
                .map(|(icon, label, keys, destructive, cb)| {
                    let row = gtk4::ListBoxRow::new();
                    let bx = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
                    bx.set_margin_top(6);
                    bx.set_margin_bottom(6);
                    bx.set_margin_start(6);
                    bx.set_margin_end(6);
                    let img = gtk4::Image::from_icon_name(icon);
                    img.set_pixel_size(16);
                    if destructive {
                        img.add_css_class("yank-destructive");
                    }
                    bx.append(&img);
                    let lbl = gtk4::Label::new(Some(&label));
                    lbl.set_hexpand(true);
                    lbl.set_xalign(0.0);
                    if destructive {
                        lbl.add_css_class("yank-destructive");
                    }
                    bx.append(&lbl);
                    if !keys.is_empty() {
                        bx.append(&key_cap_group(keys));
                    }
                    row.set_child(Some(&bx));
                    list.append(&row);
                    cb
                })
                .collect(),
        );

        let cbs_clone = callbacks.clone();
        list.connect_row_activated(move |_, row| {
            let idx = row.index();
            if idx >= 0
                && let Some(cb) = cbs_clone.get(idx as usize)
            {
                cb();
            }
        });

        container.append(&list);
        popover.set_child(Some(&container));

        let this = self.clone();
        popover.connect_closed(move |pop| {
            let _ = this.active_popover.borrow_mut().take();
            let pop_ref = pop.clone();
            glib::idle_add_local_once(move || {
                if pop_ref.parent().is_some() {
                    pop_ref.unparent();
                }
            });
        });

        popover.popup();
        *self.active_popover.borrow_mut() = Some(popover);
    }
}

fn build_clip_row(clip: &ClipItem, shortcut_num: Option<usize>) -> gtk4::ListBoxRow {
    let row = gtk4::ListBoxRow::new();
    row.add_css_class("yank-clip-row");
    let bx = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
    bx.set_valign(gtk4::Align::Center);
    bx.set_margin_start(4);
    bx.set_margin_end(4);

    if let Some(swatch) = clip.swatch_color() {
        bx.append(&color_swatch_widget(&swatch, 20));
    } else if clip.kind == ClipKind::Image {
        if let Some(bytes) = &clip.image_thumb {
            let gbytes = glib::Bytes::from(bytes);
            if let Ok(texture) = gdk::Texture::from_bytes(&gbytes) {
                let img = gtk4::Image::from_paintable(Some(&texture));
                img.set_pixel_size(22);
                bx.append(&img);
            } else {
                let img = gtk4::Image::from_icon_name("image-x-generic-symbolic");
                img.set_pixel_size(18);
                bx.append(&img);
            }
        } else {
            let img = gtk4::Image::from_icon_name("image-x-generic-symbolic");
            img.set_pixel_size(18);
            bx.append(&img);
        }
    } else {
        let icon_name = match clip.kind {
            ClipKind::Link => "web-browser-symbolic",
            ClipKind::Code => "utilities-terminal-symbolic",
            _ => "edit-paste-symbolic",
        };
        let img = gtk4::Image::from_icon_name(icon_name);
        img.set_pixel_size(18);
        bx.append(&img);
    }

    let title = gtk4::Label::new(Some(&clip.display_title()));
    title.add_css_class("yank-clip-title");
    title.set_hexpand(true);
    title.set_xalign(0.0);
    title.set_ellipsize(gtk4::pango::EllipsizeMode::End);
    bx.append(&title);

    if clip.pinned {
        let pin = gtk4::Image::from_icon_name("view-pin-symbolic");
        pin.set_pixel_size(14);
        pin.add_css_class("yank-row-secondary");
        bx.append(&pin);
    }

    let age = gtk4::Label::new(Some(&format_compact_age(clip.timestamp_ms)));
    age.add_css_class("yank-row-secondary");
    bx.append(&age);

    if let Some(num) = shortcut_num {
        let d = num.to_string();
        bx.append(&key_cap_group(&["Ctrl", d.as_str()]));
    }

    row.set_child(Some(&bx));
    row
}

fn digit_from_key(key: gdk::Key) -> Option<usize> {
    match key {
        gdk::Key::_1 => Some(1),
        gdk::Key::_2 => Some(2),
        gdk::Key::_3 => Some(3),
        gdk::Key::_4 => Some(4),
        gdk::Key::_5 => Some(5),
        gdk::Key::_6 => Some(6),
        gdk::Key::_7 => Some(7),
        gdk::Key::_8 => Some(8),
        gdk::Key::_9 => Some(9),
        _ => None,
    }
}

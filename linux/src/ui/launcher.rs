// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::app::AppContext;
use crate::commands::CommandId;
use crate::launcher_engine::{
    DesktopAppEntry, LauncherAction, LauncherItem, PrefixMode, ResultGroup, RowIcon,
    load_desktop_apps, query_launcher,
};
use crate::theme::{animations_enabled, motion};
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

const LAUNCHER_WIDTH: i32 = 680;
const LAUNCHER_FOLDED_HEIGHT: i32 = 56;
const RESULTS_MAX_HEIGHT: i32 = 380;
const UNFOLD_DURATION_MS: u32 = motion::STATE_MS;
const TOAST_TIMEOUT_SECONDS: u32 = 4;
const UNDO_TOAST_TIMEOUT_SECONDS: u32 = 10;

#[derive(Clone)]
pub struct LauncherWindow {
    window: adw::ApplicationWindow,
    toast_overlay: adw::ToastOverlay,
    search_bar: gtk4::Box,
    entry: gtk4::Entry,
    prefix_pill: gtk4::Label,
    revealer: gtk4::Revealer,
    scrolled: gtk4::ScrolledWindow,
    list_box: gtk4::ListBox,
    primary_verb_label: gtk4::Label,
    enter_caps: gtk4::Box,
    actions_caps: gtk4::Box,
    panel_width: i32,
    active_popover: Rc<RefCell<Option<gtk4::Popover>>>,
    unfolded: Rc<Cell<bool>>,
    items: Rc<RefCell<Vec<LauncherItem>>>,
    row_to_item: Rc<RefCell<Vec<Option<usize>>>>,
    apps_cache: Rc<RefCell<Vec<DesktopAppEntry>>>,
    ctx: AppContext,
}

impl LauncherWindow {
    pub fn new(app: &adw::Application, ctx: AppContext) -> Self {
        let panel_width = clamped_window_width(LAUNCHER_WIDTH);
        let window = adw::ApplicationWindow::builder()
            .application(app)
            .title("Yank")
            .decorated(false)
            .resizable(false)
            .default_width(panel_width)
            .default_height(LAUNCHER_FOLDED_HEIGHT)
            .hide_on_close(true)
            .build();
        window.add_css_class("yank-floating");
        window.add_css_class("yank-launcher-window");

        let toast_overlay = adw::ToastOverlay::new();

        let panel = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        panel.add_css_class("yank-panel");
        panel.set_width_request(panel_width);

        let search_bar = gtk4::Box::new(gtk4::Orientation::Horizontal, 12);
        search_bar.add_css_class("yank-search-bar");
        search_bar.set_valign(gtk4::Align::Center);

        let glyph = brand_glyph_widget(24);
        search_bar.append(&glyph);

        let prefix_pill = gtk4::Label::new(None);
        prefix_pill.add_css_class("yank-prefix-pill");
        prefix_pill.set_visible(false);
        prefix_pill.set_valign(gtk4::Align::Center);
        search_bar.append(&prefix_pill);

        let entry = gtk4::Entry::builder()
            .placeholder_text("Search")
            .hexpand(true)
            .has_frame(false)
            .build();
        entry.add_css_class("yank-search-entry");
        search_bar.append(&entry);

        panel.append(&search_bar);

        let revealer = gtk4::Revealer::builder()
            .transition_type(gtk4::RevealerTransitionType::SlideDown)
            .transition_duration(if animations_enabled() {
                UNFOLD_DURATION_MS
            } else {
                0
            })
            .reveal_child(false)
            .visible(false)
            .build();

        let body = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        let list_box = gtk4::ListBox::new();
        list_box.add_css_class("yank-list");
        list_box.set_selection_mode(gtk4::SelectionMode::Single);
        list_box.set_activate_on_single_click(false);

        let scrolled = gtk4::ScrolledWindow::builder()
            .hscrollbar_policy(gtk4::PolicyType::Never)
            .vscrollbar_policy(gtk4::PolicyType::Automatic)
            .propagate_natural_height(true)
            .max_content_height(RESULTS_MAX_HEIGHT)
            .child(&list_box)
            .build();
        body.append(&scrolled);

        let footer = gtk4::Box::new(gtk4::Orientation::Horizontal, 12);
        footer.add_css_class("yank-footer");
        let spacer = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
        spacer.set_hexpand(true);
        footer.append(&spacer);

        let primary_box = gtk4::Box::new(gtk4::Orientation::Horizontal, 6);
        let primary_verb_label = gtk4::Label::new(Some("Open"));
        let enter_caps = key_cap_group(&["Enter"]);
        primary_box.append(&primary_verb_label);
        primary_box.append(&enter_caps);
        footer.append(&primary_box);

        let actions_box = gtk4::Box::new(gtk4::Orientation::Horizontal, 6);
        let actions_lbl = gtk4::Label::new(Some("Actions"));
        let actions_caps = key_cap_group(&["Ctrl", "K"]);
        actions_box.append(&actions_lbl);
        actions_box.append(&actions_caps);
        footer.append(&actions_box);

        body.append(&footer);
        revealer.set_child(Some(&body));
        panel.append(&revealer);

        toast_overlay.set_child(Some(&panel));
        window.set_content(Some(&toast_overlay));

        let launcher = Self {
            window,
            toast_overlay,
            search_bar,
            entry,
            prefix_pill,
            revealer,
            scrolled,
            list_box,
            primary_verb_label,
            enter_caps,
            actions_caps,
            panel_width,
            active_popover: Rc::new(RefCell::new(None)),
            unfolded: Rc::new(Cell::new(false)),
            items: Rc::new(RefCell::new(Vec::new())),
            row_to_item: Rc::new(RefCell::new(Vec::new())),
            apps_cache: Rc::new(RefCell::new(load_desktop_apps())),
            ctx,
        };
        launcher.wire_events();
        launcher
    }

    pub fn widget(&self) -> &adw::ApplicationWindow {
        &self.window
    }

    pub fn show_folded(&self) {
        self.close_popover();
        self.entry.set_text("");
        self.set_unfolded(false);
        self.ctx.capture_clipboard_now();
        self.window.present();
        self.entry.grab_focus();
    }

    pub fn toggle(&self) {
        if self.window.is_visible() {
            self.window.set_visible(false);
        } else {
            self.show_folded();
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

    pub fn refresh_if_visible(&self) {
        if self.window.is_visible() && self.unfolded.get() {
            self.rebuild_results();
        }
    }

    fn set_unfolded(&self, open: bool) {
        self.unfolded.set(open);
        self.revealer.set_transition_duration(if animations_enabled() {
            UNFOLD_DURATION_MS
        } else {
            0
        });
        if open {
            self.search_bar.add_css_class("unfolded");
            self.rebuild_results();
            self.revealer.set_visible(true);
            self.revealer.set_reveal_child(true);
            self.window.set_size_request(self.panel_width, -1);
            self.window.set_default_size(self.panel_width, -1);
        } else {
            self.search_bar.remove_css_class("unfolded");
            self.revealer.set_reveal_child(false);
            self.revealer.set_visible(false);
            self.prefix_pill.set_visible(false);
            self.window
                .set_size_request(self.panel_width, LAUNCHER_FOLDED_HEIGHT);
            self.window
                .set_default_size(self.panel_width, LAUNCHER_FOLDED_HEIGHT);
        }
    }

    fn wire_events(&self) {
        let this = self.clone();
        self.window.connect_is_active_notify(move |w| {
            if w.is_active() {
                this.ctx.capture_clipboard_now();
            }
        });

        let click = gtk4::GestureClick::new();
        let this = self.clone();
        click.connect_pressed(move |_, _, _, _| {
            if !this.unfolded.get() {
                this.set_unfolded(true);
            }
        });
        self.search_bar.add_controller(click);

        let this = self.clone();
        self.entry.connect_changed(move |entry| {
            let text = entry.text();
            if !text.is_empty() && !this.unfolded.get() {
                this.set_unfolded(true);
            } else if this.unfolded.get() {
                this.rebuild_results();
            }
        });

        let this = self.clone();
        self.list_box.connect_row_activated(move |_, row| {
            let idx = row.index();
            if idx >= 0
                && let Some(item_idx) = this.row_to_item.borrow().get(idx as usize).copied().flatten()
            {
                this.activate_item(item_idx);
            }
        });

        let this = self.clone();
        self.list_box.connect_row_selected(move |_, row| {
            if let Some(row) = row {
                let idx = row.index();
                if idx >= 0
                    && let Some(item_idx) = this.row_to_item.borrow().get(idx as usize).copied().flatten()
                    && let Some(item) = this.items.borrow().get(item_idx)
                {
                    this.primary_verb_label.set_text(item.primary_verb);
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
                return this.handle_escape();
            }

            if ctrl && (key == gdk::Key::k || key == gdk::Key::K) {
                flash_key_caps(&this.actions_caps);
                if !this.unfolded.get() {
                    this.set_unfolded(true);
                }
                this.open_actions_popover();
                return glib::Propagation::Stop;
            }

            if ctrl && key == gdk::Key::comma {
                this.ctx.run_command(CommandId::OpenPreferences);
                return glib::Propagation::Stop;
            }

            if ctrl && shift && (key == gdk::Key::c || key == gdk::Key::C) {
                if this.unfolded.get()
                    && let Some(item_idx) = this.selected_item_index()
                    && let Some(item) = this.items.borrow().get(item_idx).cloned()
                    && let LauncherAction::OpenFile { path } = item.action
                {
                    let path_str = path.display().to_string();
                    if this.ctx.clipboard.copy_text(&path_str) {
                        this.show_toast("Copied", None);
                    } else {
                        this.show_toast("Could not copy path", None);
                    }
                    return glib::Propagation::Stop;
                }
            }

            if ctrl && shift && (key == gdk::Key::p || key == gdk::Key::P) {
                if this.unfolded.get()
                    && let Some(item_idx) = this.selected_item_index()
                {
                    this.toggle_pin_item(item_idx);
                    return glib::Propagation::Stop;
                }
            }

            if ctrl && let Some(num) = digit_from_key(key) {
                if !this.unfolded.get() {
                    this.set_unfolded(true);
                }
                if num > 0 && num <= this.items.borrow().len() {
                    this.activate_item(num - 1);
                    return glib::Propagation::Stop;
                }
            }

            if this.active_popover.borrow().is_some() {
                return glib::Propagation::Proceed;
            }

            match key {
                gdk::Key::Down => {
                    if !this.unfolded.get() {
                        this.set_unfolded(true);
                    } else {
                        this.move_selection(1);
                    }
                    glib::Propagation::Stop
                }
                gdk::Key::Up => {
                    if this.unfolded.get() {
                        this.move_selection(-1);
                        glib::Propagation::Stop
                    } else {
                        glib::Propagation::Proceed
                    }
                }
                gdk::Key::Return | gdk::Key::KP_Enter => {
                    if focused_widget_is_button(&this.window) {
                        return glib::Propagation::Proceed;
                    }
                    flash_key_caps(&this.enter_caps);
                    if !this.unfolded.get() {
                        this.set_unfolded(true);
                    }
                    if let Some(item_idx) = this.selected_item_index() {
                        if shift
                            && let Some(item) = this.items.borrow().get(item_idx).cloned()
                            && let LauncherAction::PasteClip { text: Some(text), .. } = item.action
                        {
                            if this.ctx.clipboard.copy_text(&text) {
                                this.show_toast("Copied as plain text", None);
                            } else {
                                this.show_toast("Could not copy clip", None);
                            }
                            return glib::Propagation::Stop;
                        }
                        this.activate_item(item_idx);
                    }
                    glib::Propagation::Stop
                }
                _ => glib::Propagation::Proceed,
            }
        });
        self.window.add_controller(key_ctrl);
    }

    fn handle_escape(&self) -> glib::Propagation {
        if self.active_popover.borrow().is_some() {
            self.close_popover();
            self.entry.grab_focus();
            return glib::Propagation::Stop;
        }
        if !self.entry.text().is_empty() {
            self.entry.set_text("");
            return glib::Propagation::Stop;
        }
        self.window.set_visible(false);
        glib::Propagation::Stop
    }

    fn rebuild_results(&self) {
        self.close_popover();
        let raw_query = self.entry.text().to_string();
        let settings = self.ctx.settings.borrow().clone();
        let (parsed_mode, parsed_query) = PrefixMode::parse(&raw_query);
        let clips = if parsed_mode == PrefixMode::None && !parsed_query.is_empty() {
            self.ctx
                .storage
                .borrow()
                .search_live_clips(parsed_query, 80, 0)
                .map(|(items, _)| items)
                .unwrap_or_default()
        } else {
            self.ctx
                .storage
                .borrow()
                .list_live_clips_page(80, 0)
                .map(|(items, _)| items)
                .unwrap_or_default()
        };
        let snippets = self
            .ctx
            .storage
            .borrow()
            .list_snippets()
            .unwrap_or_default();
        let usage = self
            .ctx
            .storage
            .borrow()
            .list_usage()
            .unwrap_or_default();

        let (mode, results) = query_launcher(
            &raw_query,
            &settings,
            &self.apps_cache.borrow(),
            &clips,
            &snippets,
            &usage,
        );

        if let Some(pill) = mode.pill_label() {
            self.prefix_pill.set_text(pill);
            self.prefix_pill.set_visible(true);
        } else {
            self.prefix_pill.set_visible(false);
        }

        while let Some(child) = self.list_box.first_child() {
            self.list_box.remove(&child);
        }

        let mut row_map: Vec<Option<usize>> = Vec::new();
        let mut last_group: Option<ResultGroup> = None;
        let mut first_selectable: Option<gtk4::ListBoxRow> = None;

        for (idx, item) in results.iter().enumerate() {
            let group_changed = last_group != Some(item.group);
            if group_changed {
                if item.group == ResultGroup::WebSearch && !row_map.is_empty() {
                    let div_row = gtk4::ListBoxRow::new();
                    div_row.set_selectable(false);
                    div_row.set_activatable(false);
                    let div = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
                    div.add_css_class("yank-divider");
                    div_row.set_child(Some(&div));
                    self.list_box.append(&div_row);
                    row_map.push(None);
                } else if !item.group.title().is_empty() {
                    let header_row = gtk4::ListBoxRow::new();
                    header_row.set_selectable(false);
                    header_row.set_activatable(false);
                    let lbl = gtk4::Label::new(Some(item.group.title()));
                    lbl.add_css_class("yank-section-title");
                    lbl.set_xalign(0.0);
                    header_row.set_child(Some(&lbl));
                    self.list_box.append(&header_row);
                    row_map.push(None);
                }
                last_group = Some(item.group);
            }

            let row = build_launcher_row(item, idx, mode == PrefixMode::None && raw_query.trim().is_empty());
            if first_selectable.is_none() {
                first_selectable = Some(row.clone());
            }
            self.list_box.append(&row);
            row_map.push(Some(idx));
        }

        *self.items.borrow_mut() = results;
        *self.row_to_item.borrow_mut() = row_map;

        if let Some(first) = first_selectable {
            self.list_box.select_row(Some(&first));
        }
    }

    fn selected_item_index(&self) -> Option<usize> {
        let row = self.list_box.selected_row()?;
        let idx = row.index();
        if idx < 0 {
            return None;
        }
        self.row_to_item
            .borrow()
            .get(idx as usize)
            .copied()
            .flatten()
    }

    fn move_selection(&self, delta: i32) {
        let map = self.row_to_item.borrow();
        let selectable: Vec<usize> = map
            .iter()
            .enumerate()
            .filter_map(|(r, item)| item.map(|_| r))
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
            self.scroll_row_into_view(&row);
        }
    }

    fn scroll_row_into_view(&self, row: &gtk4::ListBoxRow) {
        let Some(bounds) = row.compute_bounds(&self.list_box) else {
            return;
        };
        let adj = self.scrolled.vadjustment();
        let top = f64::from(bounds.y());
        let bottom = top + f64::from(bounds.height());
        let view_top = adj.value();
        let view_bottom = view_top + adj.page_size();
        if top < view_top {
            adj.set_value(top);
        } else if bottom > view_bottom {
            adj.set_value((bottom - adj.page_size()).max(0.0));
        }
    }

    fn toggle_pin_item(&self, item_idx: usize) {
        let Some(item) = self.items.borrow().get(item_idx).cloned() else {
            return;
        };
        let result = if let Some(clip_id) = item.item_key.strip_prefix("clip:") {
            let result = self
                .ctx
                .storage
                .borrow()
                .set_clip_pinned(clip_id, !item.pinned);
            self.ctx.wake_sync();
            self.ctx.schedule_next_prune();
            result
        } else {
            self.ctx
                .storage
                .borrow()
                .toggle_item_pinned(&item.item_key)
                .map(|_| ())
        };
        if let Err(err) = result {
            eprintln!("yank: could not change the pin: {err}");
            self.show_toast("Could not change the pin", None);
            return;
        }
        self.rebuild_results();
        self.show_toast(if item.pinned { "Unpinned" } else { "Pinned" }, None);
    }

    fn activate_item(&self, item_idx: usize) {
        let Some(item) = self.items.borrow().get(item_idx).cloned() else {
            return;
        };
        let _ = self.ctx.storage.borrow().record_use(&item.item_key);
        match item.action {
            LauncherAction::LaunchApp { desktop_id } => {
                if let Some(info) = gtk4::gio::AppInfo::all()
                    .into_iter()
                    .find(|app| app.id().as_deref() == Some(desktop_id.as_str()))
                {
                    if let Err(err) = info.launch(&[], gtk4::gio::AppLaunchContext::NONE) {
                        self.show_toast(&format!("Could not launch {}: {err}", item.title), None);
                        return;
                    }
                    self.window.set_visible(false);
                }
            }
            LauncherAction::OpenFile { path } => {
                let uri = gtk4::gio::File::for_path(&path).uri();
                if let Err(err) = gtk4::gio::AppInfo::launch_default_for_uri(
                    uri.as_str(),
                    gtk4::gio::AppLaunchContext::NONE,
                ) {
                    self.show_toast(&format!("Could not open {}: {err}", item.title), None);
                    return;
                }
                self.window.set_visible(false);
            }
            LauncherAction::PasteClip { clip_id, text } => {
                if let Ok(Some(clip)) = self.ctx.storage.borrow().get_clip(&clip_id) {
                    let plain = self.ctx.settings.borrow().paste_plain_by_default;
                    if self.ctx.clipboard.copy_clip(&clip, plain) {
                        self.show_toast("Copied", None);
                    } else {
                        self.show_toast("Could not copy clip", None);
                    }
                } else if let Some(text) = text {
                    if self.ctx.clipboard.copy_text(&text) {
                        self.show_toast("Copied", None);
                    } else {
                        self.show_toast("Could not copy clip", None);
                    }
                }
            }
            LauncherAction::CopySnippet { content } => {
                if self.ctx.clipboard.copy_text(&content) {
                    self.show_toast("Copied", None);
                } else {
                    self.show_toast("Could not copy snippet", None);
                }
            }
            LauncherAction::CopyText { text, feedback } => {
                if !text.is_empty() && !self.ctx.clipboard.copy_text(&text) {
                    self.show_toast("Could not copy", None);
                } else {
                    self.show_toast(&feedback, None);
                }
            }
            LauncherAction::RunCommand { command } => {
                self.ctx.run_command(command);
                if command == CommandId::ToggleDarkAppearance {
                    let is_dark = adw::StyleManager::default().is_dark();
                    let label = if is_dark {
                        "Dark appearance on"
                    } else {
                        "Dark appearance off"
                    };
                    let ctx = self.ctx.clone();
                    self.show_toast(
                        label,
                        Some(Box::new(move || {
                            ctx.run_command(CommandId::ToggleDarkAppearance);
                        })),
                    );
                    self.rebuild_results();
                }
            }
            LauncherAction::OpenPreference { page } => {
                self.ctx.open_preferences(Some(page));
            }
            LauncherAction::WebSearch { url } => {
                let _ = gtk4::gio::AppInfo::launch_default_for_uri(&url, gtk4::gio::AppLaunchContext::NONE);
                self.window.set_visible(false);
            }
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
        let Some(item_idx) = self.selected_item_index() else {
            return;
        };
        let Some(item) = self.items.borrow().get(item_idx).cloned() else {
            return;
        };

        let popover = gtk4::Popover::new();
        popover.add_css_class("yank-action-popover");
        popover.set_has_arrow(false);
        popover.set_position(gtk4::PositionType::Bottom);
        popover.set_halign(gtk4::Align::End);
        let row_w = row.width().max(LAUNCHER_WIDTH - 24);
        popover.set_pointing_to(Some(&gdk::Rectangle::new(row_w - 140, 36, 1, 1)));
        popover.set_parent(&row);

        let container = gtk4::Box::new(gtk4::Orientation::Vertical, 6);
        container.set_width_request(260);

        let search_entry = gtk4::Entry::builder()
            .placeholder_text("Search actions")
            .has_frame(false)
            .build();
        search_entry.add_css_class("yank-filter-entry");
        container.append(&search_entry);

        let sep = gtk4::Separator::new(gtk4::Orientation::Horizontal);
        container.append(&sep);

        let actions_list = gtk4::ListBox::new();
        actions_list.add_css_class("yank-list");
        actions_list.set_selection_mode(gtk4::SelectionMode::Single);

        type LauncherActionEntry = (&'static str, String, &'static [&'static str], Box<dyn Fn()>);
        let mut entries: Vec<LauncherActionEntry> = Vec::new();

        {
            let this = self.clone();
            entries.push((
                "media-playback-start-symbolic",
                item.primary_verb.to_string(),
                &["Enter"],
                Box::new(move || {
                    this.close_popover();
                    this.activate_item(item_idx);
                }),
            ));
        }

        match &item.action {
            LauncherAction::OpenFile { path } => {
                let path_str = path.display().to_string();
                let this = self.clone();
                entries.push((
                    "edit-copy-symbolic",
                    "Copy path".to_string(),
                    &["Ctrl", "Shift", "C"],
                    Box::new(move || {
                        let copied = this.ctx.clipboard.copy_text(&path_str);
                        this.close_popover();
                        this.show_toast(
                            if copied { "Copied" } else { "Could not copy path" },
                            None,
                        );
                    }),
                ));
            }
            LauncherAction::PasteClip { text: Some(text), .. } => {
                let text = text.clone();
                let this = self.clone();
                entries.push((
                    "edit-copy-symbolic",
                    "Copy as plain text".to_string(),
                    &["Shift", "Enter"],
                    Box::new(move || {
                        let copied = this.ctx.clipboard.copy_text(&text);
                        this.close_popover();
                        this.show_toast(
                            if copied {
                                "Copied as plain text"
                            } else {
                                "Could not copy clip"
                            },
                            None,
                        );
                    }),
                ));
            }
            _ => {}
        }

        {
            let this = self.clone();
            let pin_label = if item.pinned { "Unpin" } else { "Pin" }.to_string();
            entries.push((
                "view-pin-symbolic",
                pin_label,
                &["Ctrl", "Shift", "P"],
                Box::new(move || {
                    this.close_popover();
                    this.toggle_pin_item(item_idx);
                }),
            ));
        }

        let query = self.entry.text().to_string();
        if !query.trim().is_empty() {
            let this = self.clone();
            let key = item.item_key.clone();
            entries.push((
                "starred-symbolic",
                "Keep as top result".to_string(),
                &[],
                Box::new(move || {
                    let saved = this
                        .ctx
                        .storage
                        .borrow()
                        .set_item_top_hit(&key, query.trim());
                    this.close_popover();
                    if let Err(err) = saved {
                        eprintln!("yank: could not save the top result: {err}");
                        this.show_toast("Could not save as top result", None);
                        return;
                    }
                    this.rebuild_results();
                    this.show_toast("Saved as top result", None);
                }),
            ));
        }

        {
            let this = self.clone();
            entries.push((
                "emblem-system-symbolic",
                "Preferences…".to_string(),
                &["Ctrl", ","],
                Box::new(move || {
                    this.close_popover();
                    this.ctx.run_command(CommandId::OpenPreferences);
                }),
            ));
        }

        let callbacks: Rc<Vec<Box<dyn Fn()>>> = Rc::new(
            entries
                .into_iter()
                .map(|(icon, label, keys, cb)| {
                    let row = gtk4::ListBoxRow::new();
                    row.set_widget_name(&label.to_ascii_lowercase());
                    let bx = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
                    bx.set_margin_top(6);
                    bx.set_margin_bottom(6);
                    bx.set_margin_start(6);
                    bx.set_margin_end(6);
                    let img = gtk4::Image::from_icon_name(icon);
                    img.set_pixel_size(16);
                    bx.append(&img);
                    let lbl = gtk4::Label::new(Some(&label));
                    lbl.set_hexpand(true);
                    lbl.set_xalign(0.0);
                    bx.append(&lbl);
                    if !keys.is_empty() {
                        bx.append(&key_cap_group(keys));
                    }
                    row.set_child(Some(&bx));
                    actions_list.append(&row);
                    cb
                })
                .collect(),
        );

        let cbs_activate = callbacks.clone();
        actions_list.connect_row_activated(move |_, row| {
            let idx = row.index();
            if idx >= 0
                && let Some(cb) = cbs_activate.get(idx as usize)
            {
                cb();
            }
        });

        let list_for_filter = actions_list.clone();
        search_entry.connect_changed(move |entry| {
            let q = entry.text().to_ascii_lowercase();
            let mut child = list_for_filter.first_child();
            while let Some(widget) = child {
                let matches = q.is_empty() || widget.widget_name().as_str().contains(&q);
                widget.set_visible(matches);
                child = widget.next_sibling();
            }
        });

        if let Some(first) = actions_list.row_at_index(0) {
            actions_list.select_row(Some(&first));
        }

        container.append(&actions_list);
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
        search_entry.grab_focus();
        *self.active_popover.borrow_mut() = Some(popover);
    }
}

fn build_launcher_row(item: &LauncherItem, index: usize, show_pinned_shortcut: bool) -> gtk4::ListBoxRow {
    let row = gtk4::ListBoxRow::new();
    row.add_css_class("yank-launcher-row");
    let bx = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
    bx.set_valign(gtk4::Align::Center);
    bx.set_margin_start(4);
    bx.set_margin_end(4);

    match &item.icon {
        RowIcon::None => {}
        RowIcon::Gio(gicon) => {
            let img = gtk4::Image::from_gicon(gicon);
            img.set_pixel_size(22);
            bx.append(&img);
        }
        RowIcon::Named(name) => {
            let img = gtk4::Image::from_icon_name(name);
            img.set_pixel_size(20);
            bx.append(&img);
        }
        RowIcon::ColorSwatch(css) => {
            bx.append(&color_swatch_widget(css, 20));
        }
        RowIcon::Emoji(glyph) => {
            let lbl = gtk4::Label::new(Some(glyph));
            lbl.set_width_request(24);
            bx.append(&lbl);
        }
    }

    let title = gtk4::Label::new(Some(&item.title));
    title.add_css_class("yank-row-title");
    title.set_hexpand(true);
    title.set_xalign(0.0);
    title.set_ellipsize(gtk4::pango::EllipsizeMode::End);
    bx.append(&title);

    if !item.secondary.is_empty() {
        let secondary = gtk4::Label::new(Some(&item.secondary));
        secondary.add_css_class("yank-row-secondary");
        secondary.set_ellipsize(gtk4::pango::EllipsizeMode::End);
        bx.append(&secondary);
    }

    if show_pinned_shortcut && item.group == ResultGroup::Pinned && index < 5 {
        let digit = (index + 1).to_string();
        bx.append(&key_cap_group(&["Ctrl", digit.as_str()]));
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

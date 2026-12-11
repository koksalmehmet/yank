// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::app::AppContext;
use crate::clipboard::PASTE_DELAY_MS;
use crate::commands::CommandId;
use crate::launcher_engine::{
    AgentWatch, DesktopAppEntry, LauncherAction, LauncherItem, PanelLive, ResultGroup, RowIcon, load_desktop_apps,
    query_panel,
};
use crate::storage::{ClipItem, ClipKind, now_millis};
use crate::sync::saved::{FileOrigin, KIND_FILE, KIND_MEETING, KIND_NOTE, KIND_PAGE, KIND_VOICE, SavedRecord};
use crate::ui::library::{self, DetailActions, DetailView};
use crate::ui::meeting;
use crate::ui::{app_tile, clamped_window_width, color_swatch_widget, focused_widget_is_button, key_cap_group};
use gtk4::gdk;
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

const PANEL_WIDTH: i32 = 680;
const SEARCH_ICON_SIZE: i32 = 22;
const RESULTS_MAX_HEIGHT: i32 = 460;
const CLIP_QUERY_LIMIT: usize = 80;
const PREVIEW_WIDTH: i32 = 360;
const PREVIEW_MAX_HEIGHT: i32 = 280;
const ACTIONS_WIDTH: i32 = 260;
const TOAST_TIMEOUT_SECONDS: u32 = 4;
const EMPTY_MESSAGE: &str = "Copy something. It shows up here.";
/// How many characters of a clip's title the delete toast shows.
const TOAST_TITLE_CHARS: usize = 40;
const PAUSED_MESSAGE: &str = "Paused. New copies are not kept.";
const MARKED_CLASS: &str = "yank-marked";
const MARK_TEXT_ONLY_MESSAGE: &str = "Only text clips can be pasted together";
const LIST_PAGE: &str = "list";
const DETAIL_PAGE: &str = "detail";
const UNDO_TOAST_SECONDS: u32 = 8;
const ITEM_GONE_MESSAGE: &str = "That item is no longer in Saved";
const HAND_OFF_ICON: &str = "utilities-terminal-symbolic";
const HAND_OFF_LABEL: &str = "Hand off to agent";
const NOTHING_THIS_MORNING: &str = "Nothing to come back to today.";

/// A clip's title cut to what the delete toast shows.
fn short_title(title: &str) -> String {
    let mut shown: String = title.chars().take(TOAST_TITLE_CHARS).collect();
    if title.chars().count() > TOAST_TITLE_CHARS {
        shown.push('…');
    }
    shown
}

#[derive(Default)]
struct PendingClipUndo {
    deadline: Option<i64>,
    toast: Option<adw::Toast>,
    /// The title of the clip deleted last, which the toast names while it is the only one waiting.
    last_title: String,
}

#[derive(Clone)]
pub struct PanelWindow {
    window: adw::ApplicationWindow,
    toast_overlay: adw::ToastOverlay,
    search_bar: gtk4::Box,
    stack: gtk4::Stack,
    detail_host: gtk4::Box,
    /// Keeps what the open detail view holds, while one is open.
    detail_flush: Rc<RefCell<Option<Rc<dyn Fn()>>>>,
    entry: gtk4::Entry,
    paused_banner: gtk4::Box,
    empty_label: gtk4::Label,
    scrolled: gtk4::ScrolledWindow,
    list_box: gtk4::ListBox,
    panel_width: i32,
    active_popover: Rc<RefCell<Option<gtk4::Popover>>>,
    items: Rc<RefCell<Vec<LauncherItem>>>,
    row_to_item: Rc<RefCell<Vec<Option<usize>>>>,
    row_hints: Rc<RefCell<Vec<Option<gtk4::Box>>>>,
    apps_cache: Rc<RefCell<Vec<DesktopAppEntry>>>,
    pending_undo: Rc<RefCell<PendingClipUndo>>,
    /// The clips marked for "Paste several", in the order they were marked.
    marks: Rc<RefCell<Vec<String>>>,
    /// Whether the "This morning" rows were asked for, so they show whatever the time of day.
    digest_asked_for: Rc<Cell<bool>>,
    ctx: AppContext,
}

impl PanelWindow {
    pub fn new(app: &adw::Application, ctx: AppContext) -> Self {
        let panel_width = clamped_window_width(PANEL_WIDTH);
        let window = adw::ApplicationWindow::builder()
            .application(app)
            .title("Yank")
            .decorated(false)
            .resizable(false)
            .default_width(panel_width)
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
        let search_icon = gtk4::Image::from_icon_name("system-search-symbolic");
        search_icon.set_pixel_size(SEARCH_ICON_SIZE);
        search_bar.append(&search_icon);
        let entry = gtk4::Entry::builder()
            .placeholder_text("Search")
            .hexpand(true)
            .has_frame(false)
            .build();
        entry.add_css_class("yank-search-entry");
        entry.update_property(&[gtk4::accessible::Property::Label("Search")]);
        search_bar.append(&entry);
        search_bar.append(&app_tile());
        panel.append(&search_bar);

        let paused_banner = gtk4::Box::new(gtk4::Orientation::Horizontal, 12);
        paused_banner.add_css_class("yank-banner");
        let paused_icon = gtk4::Image::from_icon_name("media-playback-pause-symbolic");
        paused_icon.set_pixel_size(16);
        paused_banner.append(&paused_icon);
        let paused_label = gtk4::Label::new(Some(PAUSED_MESSAGE));
        paused_label.set_hexpand(true);
        paused_label.set_xalign(0.0);
        paused_banner.append(&paused_label);
        let resume_button = gtk4::Button::with_label("Resume");
        {
            let ctx_resume = ctx.clone();
            resume_button.connect_clicked(move |_| ctx_resume.run_command(CommandId::TogglePauseCapture));
        }
        paused_banner.append(&resume_button);
        paused_banner.set_visible(false);
        panel.append(&paused_banner);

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

        let list_page = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        list_page.append(&scrolled);

        let empty_label = gtk4::Label::new(Some(EMPTY_MESSAGE));
        empty_label.add_css_class("yank-row-secondary");
        empty_label.set_margin_top(24);
        empty_label.set_margin_bottom(24);
        empty_label.set_visible(false);
        list_page.append(&empty_label);

        let detail_host = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        let stack = gtk4::Stack::new();
        stack.set_hhomogeneous(false);
        stack.set_vhomogeneous(false);
        stack.add_named(&list_page, Some(LIST_PAGE));
        stack.add_named(&detail_host, Some(DETAIL_PAGE));
        panel.append(&stack);

        // Files dropped on the panel become file clips.
        let drop = gtk4::DropTarget::new(gdk::FileList::static_type(), gdk::DragAction::COPY);
        {
            let ctx = ctx.clone();
            drop.connect_drop(move |_, value, _, _| {
                let Ok(files) = value.get::<gdk::FileList>() else {
                    return false;
                };
                let paths: Vec<_> = files.files().into_iter().filter_map(|file| file.path()).collect();
                for path in &paths {
                    ctx.save_file(path, FileOrigin::Shelf, false);
                }
                !paths.is_empty()
            });
        }
        panel.add_controller(drop);

        toast_overlay.set_child(Some(&panel));
        window.set_content(Some(&toast_overlay));

        let this = Self {
            window,
            toast_overlay,
            search_bar,
            stack,
            detail_host,
            detail_flush: Rc::new(RefCell::new(None)),
            entry,
            paused_banner,
            empty_label,
            scrolled,
            list_box,
            panel_width,
            active_popover: Rc::new(RefCell::new(None)),
            items: Rc::new(RefCell::new(Vec::new())),
            row_to_item: Rc::new(RefCell::new(Vec::new())),
            row_hints: Rc::new(RefCell::new(Vec::new())),
            apps_cache: Rc::new(RefCell::new(load_desktop_apps())),
            pending_undo: Rc::new(RefCell::new(PendingClipUndo::default())),
            marks: Rc::new(RefCell::new(Vec::new())),
            digest_asked_for: Rc::new(Cell::new(false)),
            ctx,
        };
        this.wire_events();
        this
    }

    pub fn widget(&self) -> &adw::ApplicationWindow {
        &self.window
    }

    pub fn show(&self) {
        self.show_with_digest(false);
    }

    fn show_with_digest(&self, asked_for: bool) {
        self.digest_asked_for.set(asked_for);
        self.ctx.note_front_window();
        self.leave_detail(false);
        self.close_popover();
        self.marks.borrow_mut().clear();
        self.entry.set_text("");
        self.ctx.capture_clipboard_now();
        self.refresh();
        self.refresh_undo_toast();
        self.window.set_size_request(self.panel_width, -1);
        self.window.present();
        self.entry.grab_focus();
    }

    pub fn toggle(&self) {
        if self.window.is_visible() {
            self.window.set_visible(false);
        } else {
            self.show();
        }
    }

    pub fn show_toast(&self, title: &str) {
        let toast = adw::Toast::new(title);
        toast.set_timeout(TOAST_TIMEOUT_SECONDS);
        self.toast_overlay.add_toast(toast);
    }

    /// A toast that offers to undo what was just done.
    fn show_undo_toast(&self, title: &str, undo: impl Fn() + 'static) {
        let toast = adw::Toast::new(title);
        toast.set_timeout(UNDO_TOAST_SECONDS);
        toast.set_button_label(Some("Undo"));
        toast.connect_button_clicked(move |_| undo());
        self.toast_overlay.add_toast(toast);
    }

    pub fn refresh_if_visible(&self) {
        if self.window.is_visible() {
            self.refresh();
        }
    }

    pub fn refresh(&self) {
        self.rebuild_results();
    }

    fn wire_events(&self) {
        let this = self.clone();
        self.window.connect_is_active_notify(move |w| {
            if w.is_active() {
                this.ctx.capture_clipboard_now();
            }
        });

        let this = self.clone();
        self.window.connect_visible_notify(move |window| {
            if !window.is_visible() {
                this.leave_detail(false);
            }
        });

        let this = self.clone();
        self.entry.connect_changed(move |_| this.rebuild_results());

        let this = self.clone();
        self.list_box.connect_row_activated(move |_, row| {
            if let Some(item_idx) = this.item_index_for_row(row.index()) {
                this.activate_item(item_idx, false);
            }
        });

        let this = self.clone();
        self.list_box.connect_row_selected(move |_, row| {
            let selected = row.map(|row| row.index());
            for (index, hint) in this.row_hints.borrow().iter().enumerate() {
                if let Some(hint) = hint {
                    hint.set_visible(selected == Some(index as i32));
                }
            }
        });

        let key_ctrl = gtk4::EventControllerKey::new();
        key_ctrl.set_propagation_phase(gtk4::PropagationPhase::Capture);
        let this = self.clone();
        key_ctrl.connect_key_pressed(move |_, key, _code, state| this.handle_key(key, state));
        self.window.add_controller(key_ctrl);
    }

    fn handle_key(&self, key: gdk::Key, state: gdk::ModifierType) -> glib::Propagation {
        let ctrl = state.contains(gdk::ModifierType::CONTROL_MASK);
        let shift = state.contains(gdk::ModifierType::SHIFT_MASK);
        let entry_empty = self.entry.text().is_empty();

        if self.detail_flush.borrow().is_some() {
            if key == gdk::Key::Escape {
                self.leave_detail(true);
                return glib::Propagation::Stop;
            }
            return glib::Propagation::Proceed;
        }

        if key == gdk::Key::Escape {
            if self.active_popover.borrow().is_some() {
                self.close_popover();
                self.entry.grab_focus();
            } else {
                self.window.set_visible(false);
            }
            return glib::Propagation::Stop;
        }

        if ctrl && (key == gdk::Key::k || key == gdk::Key::K) {
            self.open_actions_popover();
            return glib::Propagation::Stop;
        }

        if ctrl && key == gdk::Key::comma {
            self.ctx.run_command(CommandId::OpenPreferences);
            return glib::Propagation::Stop;
        }

        if ctrl
            && !shift
            && (key == gdk::Key::z || key == gdk::Key::Z)
            && entry_empty
            && self.pending_undo.borrow().deadline.is_some_and(|at| at > now_millis())
        {
            self.undo_pending_deletions();
            return glib::Propagation::Stop;
        }

        if ctrl
            && let Some(number) = digit_from_key(key)
            && let Some(item_idx) = self.recent_clip_item_for_number(number)
        {
            self.activate_item(item_idx, shift);
            return glib::Propagation::Stop;
        }

        if ctrl && key == gdk::Key::space {
            self.toggle_mark();
            return glib::Propagation::Stop;
        }

        if key == gdk::Key::space && !focused_widget_is_button(&self.window) && entry_empty {
            if self.active_popover.borrow().is_some() {
                self.close_popover();
            } else {
                self.open_preview_popover();
            }
            return glib::Propagation::Stop;
        }

        if self.active_popover.borrow().is_some() {
            return glib::Propagation::Proceed;
        }

        match key {
            gdk::Key::Down => {
                self.move_selection(1);
                glib::Propagation::Stop
            }
            gdk::Key::Up => {
                self.move_selection(-1);
                glib::Propagation::Stop
            }
            gdk::Key::Delete | gdk::Key::BackSpace => {
                // Never hijack editing keys while the user is editing text in the search entry.
                // In GTK4, gtk4::Entry delegates focus to its internal gtk4::Text child.
                let entry_focused = self.entry.has_focus()
                    || self.entry.delegate().is_some_and(|d| d.has_focus())
                    || gtk4::prelude::GtkWindowExt::focus(&self.window).is_some_and(|w| {
                        w == *self.entry.upcast_ref::<gtk4::Widget>() || w.is_ancestor(&self.entry)
                    });
                let deliberate_delete = (shift && key == gdk::Key::Delete)
                    || (ctrl && entry_empty && key == gdk::Key::BackSpace)
                    || (!entry_focused && key == gdk::Key::Delete);
                if deliberate_delete && let Some(item_idx) = self.selected_item_index() {
                    self.delete_item(item_idx);
                    return glib::Propagation::Stop;
                }
                glib::Propagation::Proceed
            }
            gdk::Key::Return | gdk::Key::KP_Enter => {
                if focused_widget_is_button(&self.window) {
                    return glib::Propagation::Proceed;
                }
                if !self.marks.borrow().is_empty() {
                    self.paste_marked();
                } else if let Some(item_idx) = self.selected_item_index() {
                    self.activate_item(item_idx, shift);
                }
                glib::Propagation::Stop
            }
            _ => glib::Propagation::Proceed,
        }
    }

    fn rebuild_results(&self) {
        self.close_popover();
        let query = self.entry.text().to_string();
        let trimmed = query.trim();
        let settings = self.ctx.settings.borrow().clone();
        let storage = self.ctx.storage.borrow();
        let clip_page = if trimmed.is_empty() {
            storage.list_live_clips_page(CLIP_QUERY_LIMIT, 0)
        } else {
            storage.search_live_clips(trimmed, CLIP_QUERY_LIMIT, 0)
        };
        let clips = match clip_page {
            Ok((items, _)) => items,
            Err(err) => {
                eprintln!("yank: could not read clips: {err}");
                Vec::new()
            }
        };
        let snippets = storage.list_snippets().unwrap_or_else(|err| {
            eprintln!("yank: could not read Saved items: {err}");
            Vec::new()
        });
        let saved = storage.live_saved().unwrap_or_else(|err| {
            eprintln!("yank: could not read the library: {err}");
            Vec::new()
        });
        let usage = storage.list_usage().unwrap_or_else(|err| {
            eprintln!("yank: could not read usage: {err}");
            Vec::new()
        });
        drop(storage);
        let local_device = settings.device_name.clone();

        let morning = if trimmed.is_empty() {
            self.ctx.digest_for_panel(self.digest_asked_for.get())
        } else {
            None
        };
        let results = query_panel(
            &query,
            &settings,
            &self.apps_cache.borrow(),
            &clips,
            &snippets,
            &saved,
            &usage,
            &local_device,
            &PanelLive {
                morning: morning.as_ref(),
                agent_watch: &|| AgentWatch {
                    on: self.ctx.is_keeping_agents_awake(),
                    sessions: crate::keep_awake::agent_sessions(),
                },
            },
        );

        self.paused_banner.set_visible(settings.capture_paused);
        let can_paste = self.ctx.clipboard.can_auto_paste();

        while let Some(child) = self.list_box.first_child() {
            self.list_box.remove(&child);
        }

        let mut row_map: Vec<Option<usize>> = Vec::new();
        let mut hints: Vec<Option<gtk4::Box>> = Vec::new();
        let mut last_group: Option<ResultGroup> = None;
        let mut first_selectable: Option<gtk4::ListBoxRow> = None;

        for (idx, item) in results.iter().enumerate() {
            if last_group != Some(item.group) {
                if item.group == ResultGroup::WebSearch && !row_map.is_empty() {
                    let divider_row = gtk4::ListBoxRow::new();
                    divider_row.set_selectable(false);
                    divider_row.set_activatable(false);
                    let divider = gtk4::Box::new(gtk4::Orientation::Horizontal, 0);
                    divider.add_css_class("yank-divider");
                    divider_row.set_child(Some(&divider));
                    self.list_box.append(&divider_row);
                    row_map.push(None);
                    hints.push(None);
                } else if !item.group.title().is_empty() {
                    let header_row = gtk4::ListBoxRow::new();
                    header_row.set_selectable(false);
                    header_row.set_activatable(false);
                    let title = gtk4::Label::new(Some(&item.group.title().to_uppercase()));
                    title.add_css_class("yank-section-title");
                    title.set_xalign(0.0);
                    header_row.set_child(Some(&title));
                    self.list_box.append(&header_row);
                    row_map.push(None);
                    hints.push(None);
                }
                last_group = Some(item.group);
            }

            let (row, hint) = build_row(item, can_paste);
            if let LauncherAction::OpenSaved { id } = &item.action {
                self.attach_file_drag(&row, id);
            }
            if Self::clip_id_of(item).is_some_and(|id| self.marks.borrow().iter().any(|marked| marked == id)) {
                row.add_css_class(MARKED_CLASS);
            }
            if first_selectable.is_none() {
                first_selectable = Some(row.clone());
            }
            self.list_box.append(&row);
            row_map.push(Some(idx));
            hints.push(Some(hint));
        }

        let nothing_shown = results.is_empty();
        self.empty_label.set_text(&if trimmed.is_empty() {
            EMPTY_MESSAGE.to_string()
        } else {
            format!("No clips match “{trimmed}”.")
        });
        self.empty_label.set_visible(nothing_shown);
        self.scrolled.set_visible(!nothing_shown);
        *self.items.borrow_mut() = results;
        *self.row_to_item.borrow_mut() = row_map;
        *self.row_hints.borrow_mut() = hints;

        if let Some(first) = first_selectable {
            self.list_box.select_row(Some(&first));
        }
    }

    /// Lets a saved file be dragged out of its row into a file manager or another program.
    fn attach_file_drag(&self, row: &gtk4::ListBoxRow, id: &str) {
        let source = gtk4::DragSource::new();
        source.set_actions(gdk::DragAction::COPY);
        let ctx = self.ctx.clone();
        let id = id.to_string();
        source.connect_prepare(move |_, _, _| {
            let path = ctx.exported_saved_file(&id)?;
            let files = gdk::FileList::from_array(&[gtk4::gio::File::for_path(path)]);
            Some(gdk::ContentProvider::for_value(&files.to_value()))
        });
        row.add_controller(source);
    }

    fn item_index_for_row(&self, row_index: i32) -> Option<usize> {
        if row_index < 0 {
            return None;
        }
        self.row_to_item
            .borrow()
            .get(row_index as usize)
            .copied()
            .flatten()
    }

    fn selected_item_index(&self) -> Option<usize> {
        let row = self.list_box.selected_row()?;
        self.item_index_for_row(row.index())
    }

    fn selected_item(&self) -> Option<(usize, LauncherItem)> {
        let item_idx = self.selected_item_index()?;
        let item = self.items.borrow().get(item_idx).cloned()?;
        Some((item_idx, item))
    }

    /// Ctrl+1 to Ctrl+9 reach the first nine Recent clips.
    fn recent_clip_item_for_number(&self, number: usize) -> Option<usize> {
        self.items
            .borrow()
            .iter()
            .enumerate()
            .filter(|(_, item)| item.group == ResultGroup::Recent)
            .nth(number.checked_sub(1)?)
            .map(|(index, _)| index)
    }

    fn move_selection(&self, delta: i32) {
        let selectable: Vec<usize> = self
            .row_to_item
            .borrow()
            .iter()
            .enumerate()
            .filter_map(|(row, item)| item.map(|_| row))
            .collect();
        if selectable.is_empty() {
            return;
        }
        let current_row = self
            .list_box
            .selected_row()
            .map(|row| row.index().max(0) as usize);
        let next_pos = match current_row.and_then(|current| selectable.iter().position(|&row| row == current)) {
            Some(pos) => (pos as i32 + delta).rem_euclid(selectable.len() as i32) as usize,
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

    fn clip_id_of(item: &LauncherItem) -> Option<&str> {
        item.item_key.strip_prefix("clip:")
    }

    fn snippet_id_of(item: &LauncherItem) -> Option<&str> {
        item.item_key.strip_prefix("snippet:")
    }

    fn saved_id_of(item: &LauncherItem) -> Option<&str> {
        item.item_key.strip_prefix("saved:")
    }

    fn full_clip(&self, clip_id: &str) -> Option<ClipItem> {
        match self.ctx.storage.borrow().get_clip(clip_id) {
            Ok(Some(clip)) => Some(clip),
            Ok(None) => {
                self.show_toast("That clip is no longer in history");
                None
            }
            Err(err) => {
                self.show_toast(&format!("Could not load the clip: {err}"));
                None
            }
        }
    }

    fn activate_item(&self, item_idx: usize, plain: bool) {
        let Some(item) = self.items.borrow().get(item_idx).cloned() else {
            return;
        };
        if matches!(
            item.action,
            LauncherAction::LaunchApp { .. } | LauncherAction::OpenFile { .. }
        ) && let Err(err) = self.ctx.storage.borrow().record_use(&item.item_key)
        {
            eprintln!("yank: could not record use: {err}");
        }
        match item.action {
            LauncherAction::LaunchApp { desktop_id } => {
                if let Some(info) = gtk4::gio::AppInfo::all()
                    .into_iter()
                    .find(|app| app.id().as_deref() == Some(desktop_id.as_str()))
                {
                    if let Err(err) = info.launch(&[], gtk4::gio::AppLaunchContext::NONE) {
                        self.show_toast(&format!("Could not launch {}: {err}", item.title));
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
                    self.show_toast(&format!("Could not open {}: {err}", item.title));
                    return;
                }
                self.window.set_visible(false);
            }
            LauncherAction::PasteClip { clip_id, .. } => {
                if let Some(clip) = self.full_clip(&clip_id) {
                    let plain = clip.kind != ClipKind::Image
                        && (plain || self.ctx.settings.borrow().paste_plain_by_default);
                    self.paste_clip(&clip, plain);
                }
            }
            LauncherAction::CopySnippet { content, .. } => self.paste_text(&content),
            LauncherAction::OpenSaved { id } => self.open_saved(&id),
            LauncherAction::CopyText { text, feedback } => {
                if self.ctx.clipboard.copy_text(&text) {
                    self.show_toast(&feedback);
                } else {
                    self.show_toast("Could not copy");
                }
            }
            LauncherAction::RunCommand { command } => {
                self.ctx.run_command(command);
                if !command.keeps_panel_open() {
                    self.window.set_visible(false);
                }
            }
            LauncherAction::OpenAddress { url } => {
                if let Err(err) = gtk4::gio::AppInfo::launch_default_for_uri(&url, gtk4::gio::AppLaunchContext::NONE) {
                    self.show_toast(&format!("Could not open the browser: {err}"));
                    return;
                }
                self.window.set_visible(false);
            }
        }
    }

    /// Opens an item of Saved: a note to edit, a page to read, a file in its own program.
    fn open_saved(&self, id: &str) {
        let Some(stored) = self.ctx.saved_record(id) else {
            self.show_toast(ITEM_GONE_MESSAGE);
            return;
        };
        self.ctx.mark_saved_opened(id);
        match stored.record.kind.as_str() {
            KIND_NOTE => self.show_detail(library::note_editor(&self.ctx, Some(id.to_string()), &self.detail_actions())),
            KIND_PAGE if stored.record.has_text() => match library::reader(&self.ctx, id, &self.detail_actions()) {
                Some(view) => self.show_detail(view),
                None => self.show_toast(ITEM_GONE_MESSAGE),
            },
            KIND_PAGE => {
                let address = stored.record.address().unwrap_or_default();
                match AppContext::open_web_address(&address) {
                    Ok(()) => self.window.set_visible(false),
                    Err(message) => self.show_toast(&message),
                }
            }
            KIND_MEETING => match meeting::meeting_view(&self.ctx, id, &self.detail_actions()) {
                Some(view) => self.show_detail(view),
                None => self.show_toast(ITEM_GONE_MESSAGE),
            },
            KIND_FILE | KIND_VOICE => {
                self.ctx.open_saved_file(id);
                self.window.set_visible(false);
            }
            _ => {}
        }
    }

    /// The panel opens with the "This morning" rows at the top, whatever the time of day.
    pub fn open_digest(&self) {
        self.show_with_digest(true);
        if self.ctx.build_digest().is_empty() {
            self.show_toast(NOTHING_THIS_MORNING);
        }
    }

    /// The panel opens on the meeting being recorded.
    pub fn open_live_meeting(&self) {
        self.show();
        self.show_detail(meeting::live_view(&self.ctx, &self.detail_actions()));
    }

    /// The panel opens on the question for the agent the person chose.
    pub fn open_ask(&self) {
        self.show();
        if let Some(view) = self.ctx.ask_view(&self.detail_actions()) {
            self.show_detail(view);
        }
    }

    /// The panel opens on an empty note.
    pub fn open_new_note(&self) {
        self.show();
        self.show_detail(library::note_editor(&self.ctx, None, &self.detail_actions()));
    }

    fn detail_actions(&self) -> DetailActions {
        let back = self.clone();
        let deleted = self.clone();
        DetailActions {
            back: Rc::new(move || back.leave_detail(true)),
            deleted: Rc::new(move |original| {
                deleted.leave_detail(true);
                deleted.offer_undo_of_delete(original);
            }),
        }
    }

    /// Puts a note or a page where the list was.
    fn show_detail(&self, view: DetailView) {
        self.close_popover();
        self.clear_detail();
        self.detail_host.append(&view.widget);
        *self.detail_flush.borrow_mut() = Some(view.flush);
        self.search_bar.set_visible(false);
        self.stack.set_visible_child_name(DETAIL_PAGE);
        view.focus.grab_focus();
    }

    fn clear_detail(&self) {
        while let Some(child) = self.detail_host.first_child() {
            self.detail_host.remove(&child);
        }
    }

    /// Goes back to the list, keeping what was written.
    fn leave_detail(&self, show_list: bool) {
        let flush = self.detail_flush.borrow_mut().take();
        let Some(flush) = flush else {
            return;
        };
        flush();
        self.clear_detail();
        self.search_bar.set_visible(true);
        self.stack.set_visible_child_name(LIST_PAGE);
        if show_list {
            self.rebuild_results();
            self.entry.grab_focus();
        }
    }

    /// Marks or unmarks the selected text clip for "Paste several".
    fn toggle_mark(&self) {
        let (Some(row), Some((_, item))) = (self.list_box.selected_row(), self.selected_item()) else {
            return;
        };
        let Some(clip_id) = Self::clip_id_of(&item) else {
            return;
        };
        let is_text = matches!(&item.action, LauncherAction::PasteClip { text: Some(_), .. });
        if !is_text {
            self.show_toast(MARK_TEXT_ONLY_MESSAGE);
            return;
        }
        let mut marks = self.marks.borrow_mut();
        if let Some(position) = marks.iter().position(|marked| marked == clip_id) {
            marks.remove(position);
            row.remove_css_class(MARKED_CLASS);
        } else {
            marks.push(clip_id.to_string());
            row.add_css_class(MARKED_CLASS);
        }
        drop(marks);
        self.move_selection(1);
    }

    /// Pastes the marked clips as one text, one clip to a line, in the order they were marked.
    fn paste_marked(&self) {
        let ids = std::mem::take(&mut *self.marks.borrow_mut());
        let texts: Vec<String> = ids
            .iter()
            .filter_map(|id| self.full_clip(id))
            .filter_map(|clip| clip.text_content)
            .collect();
        if texts.is_empty() {
            return;
        }
        self.paste_text(&texts.join("\n"));
    }

    fn paste_clip(&self, clip: &ClipItem, plain: bool) {
        if !self.ctx.clipboard.copy_clip(clip, plain) {
            self.show_toast("Could not copy clip");
            return;
        }
        self.finish_paste(plain);
    }

    fn paste_text(&self, text: &str) {
        if !self.ctx.clipboard.copy_text(text) {
            self.show_toast("Could not copy");
            return;
        }
        self.finish_paste(false);
    }

    /// Pastes into the app that was focused before the panel opened, or says what to press.
    fn finish_paste(&self, plain: bool) {
        if self.ctx.clipboard.can_auto_paste() {
            self.window.set_visible(false);
            let ctx = self.ctx.clone();
            glib::timeout_add_local_once(Duration::from_millis(PASTE_DELAY_MS), move || {
                if !ctx.clipboard.send_paste_keystroke() {
                    let note = gtk4::gio::Notification::new("Yank");
                    note.set_body(Some("Copied — press Ctrl+V"));
                    ctx.app.send_notification(Some("paste-fallback"), &note);
                }
            });
        } else if plain {
            self.show_toast("Copied as plain text — press Ctrl+V");
        } else {
            self.show_toast("Copied — press Ctrl+V");
        }
    }

    fn copy_only(&self, item: &LauncherItem) {
        let copied = match &item.action {
            LauncherAction::PasteClip { clip_id, .. } => self
                .full_clip(clip_id)
                .is_some_and(|clip| self.ctx.clipboard.copy_clip(&clip, false)),
            LauncherAction::CopySnippet { content, .. } => self.ctx.clipboard.copy_text(content),
            LauncherAction::OpenFile { path } => self.ctx.clipboard.copy_text(&path.display().to_string()),
            LauncherAction::OpenSaved { id } => match self.ctx.saved_record(id) {
                Some(stored) => self.ctx.clipboard.copy_text(&Self::copyable_text(&self.ctx, &stored.record)),
                None => {
                    self.show_toast(ITEM_GONE_MESSAGE);
                    return;
                }
            },
            _ => return,
        };
        self.show_toast(if copied { "Copied" } else { "Could not copy" });
    }

    fn remove_from_saved(&self, item: &LauncherItem) {
        if let Some(clip_id) = Self::clip_id_of(item) {
            if let Err(err) = self.ctx.storage.borrow().set_clip_pinned(clip_id, false) {
                self.show_toast(&format!("Could not update clip: {err}"));
                return;
            }
            self.ctx.wake_sync();
            self.ctx.schedule_next_prune();
            self.rebuild_results();
            self.show_toast("Removed from Saved");
        } else if let Some(snippet_id) = Self::snippet_id_of(item) {
            self.delete_snippet(snippet_id);
        }
    }

    fn delete_snippet(&self, snippet_id: &str) {
        let snippet = match self.ctx.storage.borrow().list_snippets() {
            Ok(list) => list.into_iter().find(|snippet| snippet.id == snippet_id),
            Err(err) => {
                self.show_toast(&format!("Could not read Saved items: {err}"));
                return;
            }
        };
        let Some(mut snippet) = snippet else {
            return;
        };
        snippet.deleted = true;
        snippet.deleted_changed_at_ms = now_millis();
        snippet.needs_sync = true;
        if let Err(err) = self.ctx.storage.borrow().upsert_snippet(&snippet) {
            self.show_toast(&format!("Could not remove: {err}"));
            return;
        }
        self.ctx.wake_sync();
        self.rebuild_results();
        self.show_toast("Removed from Saved");
    }

    fn delete_item(&self, item_idx: usize) {
        let Some(item) = self.items.borrow().get(item_idx).cloned() else {
            return;
        };
        if let Some(clip_id) = Self::clip_id_of(&item) {
            self.delete_clip_with_undo(clip_id, &item.title);
        } else if let Some(snippet_id) = Self::snippet_id_of(&item) {
            self.delete_snippet(snippet_id);
        } else if let Some(saved_id) = Self::saved_id_of(&item) {
            self.delete_saved(saved_id);
        }
    }

    /// Takes an item out of Saved, and offers to bring it back.
    fn delete_saved(&self, id: &str) {
        if let Some(original) = self.ctx.delete_saved_item(id) {
            self.offer_undo_of_delete(original);
            self.rebuild_results();
        }
    }

    fn offer_undo_of_delete(&self, original: SavedRecord) {
        let ctx = self.ctx.clone();
        let title = format!("Deleted “{}”", short_title(&original.name()));
        self.show_undo_toast(&title, move || ctx.restore_saved_item(&original));
    }

    /// What copying an item of Saved puts on the clipboard.
    fn copyable_text(ctx: &AppContext, record: &SavedRecord) -> String {
        match record.kind.as_str() {
            KIND_NOTE => record.text(),
            KIND_PAGE => record.address().unwrap_or_default(),
            KIND_MEETING => ctx.meeting_transcript(&record.id),
            _ => ctx
                .exported_saved_file(&record.id)
                .map(|path| path.display().to_string())
                .unwrap_or_default(),
        }
    }

    fn undo_pending_deletions(&self) {
        let result = self.ctx.storage.borrow().restore_clips();
        match result {
            Ok(restored) => {
                self.refresh_undo_toast();
                self.ctx.schedule_clip_deletions();
                if restored != 0 {
                    self.ctx.wake_sync();
                    self.ctx.schedule_next_prune();
                    self.ctx.refresh_clip_history();
                } else {
                    self.show_toast("Undo expired");
                }
            }
            Err(err) => {
                eprintln!("yank: could not restore deleted clips: {err}");
                self.show_toast("Could not restore clips");
                let toast = self.pending_undo.borrow_mut().toast.take();
                if let Some(toast) = toast {
                    toast.dismiss();
                }
                let this = self.clone();
                glib::idle_add_local_once(move || this.refresh_undo_toast());
            }
        }
    }

    fn delete_clip_with_undo(&self, clip_id: &str, title: &str) {
        let result = self.ctx.storage.borrow().mark_clip_deleted(clip_id);
        match result {
            Ok(changed) => {
                if changed {
                    self.pending_undo.borrow_mut().last_title = short_title(title);
                    self.ctx.schedule_clip_deletions();
                    self.refresh_undo_toast();
                }
                self.ctx.refresh_clip_history();
            }
            Err(err) => {
                eprintln!("yank: could not delete clip: {err}");
                self.show_toast("Could not delete clip");
            }
        }
    }

    pub fn refresh_undo_toast(&self) {
        let (count, deadline) = match self.ctx.storage.borrow().pending_clip_undo() {
            Ok(pending) => pending,
            Err(err) => {
                eprintln!("yank: could not read pending clip undo: {err}");
                return;
            }
        };
        let existing = {
            let mut state = self.pending_undo.borrow_mut();
            state.deadline = deadline;
            if deadline.is_some() { state.toast.clone() } else { state.toast.take() }
        };
        if deadline.is_none() {
            if let Some(toast) = existing {
                toast.dismiss();
            }
            return;
        }

        let title = if count == 1 {
            format!("Deleted “{}”", self.pending_undo.borrow().last_title)
        } else {
            format!("{count} clips deleted")
        };
        if let Some(toast) = existing {
            toast.set_title(&title);
            return;
        }

        let toast = adw::Toast::new(&title);
        toast.set_timeout(0);
        toast.set_priority(adw::ToastPriority::High);
        toast.set_button_label(Some("Undo"));
        let this = self.clone();
        toast.connect_button_clicked(move |_| this.undo_pending_deletions());
        let pending = self.pending_undo.clone();
        toast.connect_dismissed(move |dismissed| {
            let mut state = pending.borrow_mut();
            if state.toast.as_ref() == Some(dismissed) {
                state.toast = None;
            }
        });
        self.pending_undo.borrow_mut().toast = Some(toast.clone());
        self.toast_overlay.add_toast(toast);
    }

    /// The group chooser for an item, under its row.
    fn open_group_popover(&self, row: &gtk4::ListBoxRow, id: &str) {
        let popover = gtk4::Popover::new();
        popover.add_css_class("yank-action-popover");
        popover.set_has_arrow(false);
        popover.set_position(gtk4::PositionType::Bottom);
        popover.set_halign(gtk4::Align::End);
        popover.set_parent(row);
        let this = self.clone();
        popover.set_child(Some(&library::group_chooser(
            &self.ctx,
            id,
            Rc::new(move || {
                this.close_popover();
                this.rebuild_results();
            }),
        )));
        self.present_popover(popover);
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

    fn present_popover(&self, popover: gtk4::Popover) {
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

    fn open_preview_popover(&self) {
        self.close_popover();
        let Some(row) = self.list_box.selected_row() else {
            return;
        };
        let Some((_, item)) = self.selected_item() else {
            return;
        };
        let popover = gtk4::Popover::new();
        popover.add_css_class("yank-action-popover");
        popover.set_has_arrow(false);
        popover.set_position(gtk4::PositionType::Bottom);
        popover.set_parent(&row);

        let body = gtk4::Box::new(gtk4::Orientation::Vertical, 8);
        body.set_width_request(PREVIEW_WIDTH);
        body.set_margin_top(8);
        body.set_margin_bottom(8);
        body.set_margin_start(8);
        body.set_margin_end(8);

        let title = gtk4::Label::new(Some(&item.title));
        title.add_css_class("heading");
        title.set_xalign(0.0);
        title.set_wrap(true);
        body.append(&title);
        if !item.secondary.is_empty() {
            let meta = gtk4::Label::new(Some(&item.secondary));
            meta.add_css_class("yank-row-secondary");
            meta.set_xalign(0.0);
            body.append(&meta);
        }

        match &item.action {
            LauncherAction::PasteClip { clip_id, text } => {
                let image = self
                    .full_clip(clip_id)
                    .filter(|clip| clip.kind == ClipKind::Image)
                    .and_then(|clip| clip.image_bytes)
                    .and_then(|bytes| gdk::Texture::from_bytes(&glib::Bytes::from(&bytes)).ok());
                if let Some(texture) = image {
                    let picture = gtk4::Picture::for_paintable(&texture);
                    picture.set_content_fit(gtk4::ContentFit::ScaleDown);
                    picture.set_height_request(PREVIEW_MAX_HEIGHT);
                    body.append(&picture);
                } else if let Some(text) = text {
                    body.append(&text_preview(text));
                }
            }
            LauncherAction::OpenSaved { id } => {
                if let Some(stored) = self.ctx.saved_record(id).filter(|stored| stored.record.kind == KIND_NOTE) {
                    body.append(&text_preview(&stored.record.text()));
                }
            }
            LauncherAction::CopySnippet { content, .. } => {
                let text = gtk4::Label::new(Some(content));
                text.set_xalign(0.0);
                text.set_wrap(true);
                text.set_selectable(true);
                body.append(&text);
            }
            _ => {}
        }

        popover.set_child(Some(&body));
        self.present_popover(popover);
    }

    pub fn open_actions_popover(&self) {
        self.close_popover();
        let Some(row) = self.list_box.selected_row() else {
            return;
        };
        let Some((item_idx, item)) = self.selected_item() else {
            return;
        };

        let popover = gtk4::Popover::new();
        popover.add_css_class("yank-action-popover");
        popover.set_has_arrow(false);
        popover.set_position(gtk4::PositionType::Bottom);
        popover.set_halign(gtk4::Align::End);
        popover.set_parent(&row);

        let container = gtk4::Box::new(gtk4::Orientation::Vertical, 6);
        container.set_width_request(ACTIONS_WIDTH);

        let search_entry = gtk4::Entry::builder()
            .placeholder_text("Search actions")
            .has_frame(false)
            .build();
        search_entry.add_css_class("yank-filter-entry");
        container.append(&search_entry);
        container.append(&gtk4::Separator::new(gtk4::Orientation::Horizontal));

        let actions_list = gtk4::ListBox::new();
        actions_list.add_css_class("yank-list");
        actions_list.set_selection_mode(gtk4::SelectionMode::Single);

        type ActionEntry = (&'static str, String, &'static [&'static str], bool, Box<dyn Fn()>);
        let mut entries: Vec<ActionEntry> = Vec::new();

        let primary_label = match item.action {
            LauncherAction::PasteClip { .. } | LauncherAction::CopySnippet { .. } => {
                if self.ctx.clipboard.can_auto_paste() { "Paste" } else { "Copy" }
            }
            _ => item.primary_verb,
        };
        {
            let this = self.clone();
            entries.push((
                "media-playback-start-symbolic",
                primary_label.to_string(),
                &["Enter"],
                false,
                Box::new(move || {
                    this.close_popover();
                    this.activate_item(item_idx, false);
                }),
            ));
        }

        let is_text_clip = matches!(&item.action, LauncherAction::PasteClip { text: Some(_), .. });
        if is_text_clip {
            let this = self.clone();
            entries.push((
                "text-x-generic-symbolic",
                "Paste as plain text".to_string(),
                &["Shift", "Enter"],
                false,
                Box::new(move || {
                    this.close_popover();
                    this.activate_item(item_idx, true);
                }),
            ));
        }

        if matches!(
            item.action,
            LauncherAction::PasteClip { .. }
                | LauncherAction::CopySnippet { .. }
                | LauncherAction::OpenFile { .. }
                | LauncherAction::OpenSaved { .. }
        ) {
            let this = self.clone();
            let copy_item = item.clone();
            let saved_kind = Self::saved_id_of(&item)
                .and_then(|id| self.ctx.saved_record(id))
                .map(|stored| stored.record.kind);
            let label = if matches!(item.action, LauncherAction::OpenFile { .. })
                || matches!(saved_kind.as_deref(), Some(KIND_FILE | KIND_VOICE))
            {
                "Copy path"
            } else {
                "Copy"
            };
            entries.push((
                "edit-copy-symbolic",
                label.to_string(),
                &[],
                false,
                Box::new(move || {
                    this.close_popover();
                    this.copy_only(&copy_item);
                }),
            ));
        }

        if let LauncherAction::PasteClip { text: Some(text), .. } = &item.action
            && !item.saved
        {
            let this = self.clone();
            let name = item.title.clone();
            let body = text.clone();
            entries.push((
                "document-save-symbolic",
                "Save…".to_string(),
                &[],
                false,
                Box::new(move || {
                    this.close_popover();
                    this.ctx.open_save_dialog(Some((name.clone(), body.clone())));
                }),
            ));
        }

        if let Some(clip_id) = Self::clip_id_of(&item) {
            let this = self.clone();
            let clip_id = clip_id.to_string();
            entries.push((
                "emblem-documents-symbolic",
                "Save to library".to_string(),
                &[],
                false,
                Box::new(move || {
                    this.close_popover();
                    if let Some(clip) = this.full_clip(&clip_id) {
                        this.ctx.save_clip(&clip);
                    }
                }),
            ));
        }

        if let Some(clip_id) = Self::clip_id_of(&item) {
            let this = self.clone();
            let clip_id = clip_id.to_string();
            entries.push((
                HAND_OFF_ICON,
                HAND_OFF_LABEL.to_string(),
                &[],
                false,
                Box::new(move || {
                    this.close_popover();
                    if let Some(clip) = this.full_clip(&clip_id) {
                        this.ctx.hand_off_clip(&clip);
                    }
                }),
            ));
        }

        if let Some(saved_id) = Self::saved_id_of(&item) {
            let readable = self
                .ctx
                .saved_record(saved_id)
                .is_some_and(|stored| matches!(stored.record.kind.as_str(), KIND_NOTE | KIND_PAGE));
            if readable {
                let this = self.clone();
                let id = saved_id.to_string();
                entries.push((
                    HAND_OFF_ICON,
                    HAND_OFF_LABEL.to_string(),
                    &[],
                    false,
                    Box::new(move || {
                        this.close_popover();
                        this.ctx.hand_off_saved(&id);
                    }),
                ));
            }
            let this = self.clone();
            let id = saved_id.to_string();
            let row_for_group = row.clone();
            entries.push((
                "folder-symbolic",
                "Group…".to_string(),
                &[],
                false,
                Box::new(move || {
                    this.close_popover();
                    this.open_group_popover(&row_for_group, &id);
                }),
            ));
            if item.group == ResultGroup::Morning {
                let this = self.clone();
                let id = saved_id.to_string();
                entries.push((
                    "window-close-symbolic",
                    "Dismiss".to_string(),
                    &[],
                    false,
                    Box::new(move || {
                        this.close_popover();
                        this.ctx.dismiss_saved(&id);
                        this.rebuild_results();
                    }),
                ));
            }
            let is_file_clip = self
                .ctx
                .saved_record(saved_id)
                .is_some_and(|stored| stored.record.kind == KIND_FILE && !stored.record.is_kept());
            if is_file_clip {
                let this = self.clone();
                let id = saved_id.to_string();
                entries.push((
                    "document-save-symbolic",
                    "Save".to_string(),
                    &[],
                    false,
                    Box::new(move || {
                        this.close_popover();
                        this.ctx.save_file_clip(&id);
                        this.rebuild_results();
                    }),
                ));
            }
        }

        if item.saved && (Self::clip_id_of(&item).is_some() || Self::snippet_id_of(&item).is_some()) {
            let this = self.clone();
            let saved_item = item.clone();
            entries.push((
                "list-remove-symbolic",
                "Remove from Saved".to_string(),
                &[],
                false,
                Box::new(move || {
                    this.close_popover();
                    this.remove_from_saved(&saved_item);
                }),
            ));
        }

        if self.ctx.has_active_sync()
            && let Some(clip_id) = Self::clip_id_of(&item)
        {
            let this = self.clone();
            let clip_id = clip_id.to_string();
            entries.push((
                "emblem-shared-symbolic",
                "Share link".to_string(),
                &[],
                false,
                Box::new(move || {
                    this.close_popover();
                    if let Some(clip) = this.full_clip(&clip_id) {
                        this.ctx.create_share_link_for_clip(clip);
                    }
                }),
            ));
        }

        if Self::clip_id_of(&item).is_some()
            || Self::snippet_id_of(&item).is_some()
            || Self::saved_id_of(&item).is_some()
        {
            let this = self.clone();
            entries.push((
                "user-trash-symbolic",
                "Delete".to_string(),
                &["Shift", "Del"],
                true,
                Box::new(move || {
                    this.close_popover();
                    this.delete_item(item_idx);
                }),
            ));
        }

        let callbacks: Rc<Vec<Box<dyn Fn()>>> = Rc::new(
            entries
                .into_iter()
                .map(|(icon, label, keys, destructive, cb)| {
                    let action_row = gtk4::ListBoxRow::new();
                    action_row.set_widget_name(&label.to_ascii_lowercase());
                    let line = gtk4::Box::new(gtk4::Orientation::Horizontal, 8);
                    line.set_margin_top(6);
                    line.set_margin_bottom(6);
                    line.set_margin_start(6);
                    line.set_margin_end(6);
                    let image = gtk4::Image::from_icon_name(icon);
                    image.set_pixel_size(16);
                    let text = gtk4::Label::new(Some(&label));
                    text.set_hexpand(true);
                    text.set_xalign(0.0);
                    if destructive {
                        image.add_css_class("yank-destructive");
                        text.add_css_class("yank-destructive");
                    }
                    line.append(&image);
                    line.append(&text);
                    if !keys.is_empty() {
                        line.append(&key_cap_group(keys));
                    }
                    action_row.set_child(Some(&line));
                    actions_list.append(&action_row);
                    cb
                })
                .collect(),
        );

        let activate_callbacks = callbacks.clone();
        actions_list.connect_row_activated(move |_, action_row| {
            let idx = action_row.index();
            if idx >= 0
                && let Some(cb) = activate_callbacks.get(idx as usize)
            {
                cb();
            }
        });

        let list_for_filter = actions_list.clone();
        search_entry.connect_changed(move |filter| {
            let needle = filter.text().to_ascii_lowercase();
            let mut child = list_for_filter.first_child();
            while let Some(widget) = child {
                let matches = needle.is_empty() || widget.widget_name().as_str().contains(&needle);
                widget.set_visible(matches);
                child = widget.next_sibling();
            }
        });

        if let Some(first) = actions_list.row_at_index(0) {
            actions_list.select_row(Some(&first));
        }

        container.append(&actions_list);
        popover.set_child(Some(&container));
        self.present_popover(popover);
        search_entry.grab_focus();
    }
}

/// A scrolling view of some text, for the preview.
fn text_preview(text: &str) -> gtk4::ScrolledWindow {
    let view = gtk4::TextView::builder()
        .editable(false)
        .cursor_visible(false)
        .wrap_mode(gtk4::WrapMode::WordChar)
        .build();
    view.buffer().set_text(text);
    gtk4::ScrolledWindow::builder()
        .max_content_height(PREVIEW_MAX_HEIGHT)
        .propagate_natural_height(true)
        .child(&view)
        .build()
}

fn build_row(item: &LauncherItem, can_paste: bool) -> (gtk4::ListBoxRow, gtk4::Box) {
    let row = gtk4::ListBoxRow::new();
    row.add_css_class("yank-launcher-row");
    let line = gtk4::Box::new(gtk4::Orientation::Horizontal, 10);
    line.set_valign(gtk4::Align::Center);
    line.set_margin_start(4);
    line.set_margin_end(4);

    match &item.icon {
        RowIcon::Gio(gicon) => {
            let image = gtk4::Image::from_gicon(gicon);
            image.set_pixel_size(22);
            line.append(&image);
        }
        RowIcon::Named(name) => {
            let image = gtk4::Image::from_icon_name(name);
            image.set_pixel_size(18);
            image.add_css_class("yank-row-secondary");
            line.append(&image);
        }
        RowIcon::ColorSwatch(css) => {
            line.append(&color_swatch_widget(css, 18));
        }
    }

    let title = gtk4::Label::new(Some(&item.title));
    title.add_css_class("yank-row-title");
    if item.title_mono {
        title.add_css_class("monospace");
    }
    title.set_hexpand(true);
    title.set_xalign(0.0);
    title.set_ellipsize(gtk4::pango::EllipsizeMode::End);
    line.append(&title);

    if !item.secondary.is_empty() {
        let secondary = gtk4::Label::new(Some(&item.secondary));
        secondary.add_css_class("yank-row-secondary");
        if item.secondary_mono {
            secondary.add_css_class("monospace");
        }
        secondary.set_ellipsize(gtk4::pango::EllipsizeMode::End);
        line.append(&secondary);
    }

    let hint = gtk4::Box::new(gtk4::Orientation::Horizontal, 6);
    let verb = match item.action {
        LauncherAction::PasteClip { .. } | LauncherAction::CopySnippet { .. } if !can_paste => "Copy",
        _ => item.primary_verb,
    };
    let verb_label = gtk4::Label::new(Some(verb));
    verb_label.add_css_class("heading");
    let rule = gtk4::Separator::new(gtk4::Orientation::Vertical);
    rule.add_css_class("yank-hint-rule");
    hint.append(&rule);
    hint.append(&verb_label);
    hint.append(&key_cap_group(&["Enter"]));
    hint.set_visible(false);
    line.append(&hint);

    row.set_child(Some(&line));
    row.update_property(&[gtk4::accessible::Property::Label(&format!(
        "{}, {}",
        item.title, item.secondary
    ))]);
    (row, hint)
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

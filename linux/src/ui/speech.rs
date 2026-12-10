// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The Voice group of Settings: the model and its download, the language, vocabulary, word replacements, the
//! meetings and whether paired phones may type here.

use crate::app::AppContext;
use crate::audio;
use crate::provider::{self, DEFAULT_SPEECH_MODEL};
use crate::speech::{self, LANGUAGES, ModelFile};
use crate::sync::fields::{AUTO_LANGUAGE, REPLACEMENTS, SPEECH_LANGUAGE, SPEECH_MODEL, VOCABULARY, VocabularyEntry, WordReplacement};
use crate::ui::SettingsDialogExt;
use gtk4::glib;
use gtk4::prelude::*;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::Cell;
use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

const SAVE_FAILED: &str = "Could not save the setting";
const LIST_REJECTED: &str = "A word or a spelling is too long, or there are too many";
const EDITOR_WIDTH: i32 = 460;
const EDITOR_HEIGHT: i32 = 320;
const EDITOR_MARGIN: i32 = 12;
const PROGRESS_POLL_MILLIS: u64 = 300;
const AUTOMATIC: &str = "Automatic";
const ADDRESS_REJECTED: &str = "Use an https address, or http for this computer";
const ADDRESS_MISSING: &str = "Add an address";
const KEY_REJECTED: &str = "Enter a key without spaces or line breaks";
const SAVED: &str = "Saved";
const KEY_TITLE: &str = "Key";
const KEY_SAVED_TITLE: &str = "Key (saved)";
const NEEDS_RECORDER: &str = "Recording needs parec, from the pulseaudio-utils package";

/// The Voice settings, as the last groups of the General page: settings keep four pages on every platform.
pub fn add_speech_groups(page: &adw::PreferencesPage, ctx: &AppContext, dialog: &adw::Dialog) {
    page.add(&model_group(ctx, dialog));
    page.add(&provider_group(ctx, dialog));
    page.add(&words_group(ctx, dialog));
    page.add(&meetings_group(ctx, dialog));
    page.add(&phones_group(ctx));
}

fn model_group(ctx: &AppContext, dialog: &adw::Dialog) -> adw::PreferencesGroup {
    let group = adw::PreferencesGroup::builder().title("Voice").build();
    if !audio::is_available() {
        group.set_description(Some(NEEDS_RECORDER));
    }

    let fields = ctx.storage.borrow().synced_fields();
    let current = speech::model_by_id(fields.speech_model().as_deref());
    let labels: Vec<String> = speech::models()
        .iter()
        .map(|model| format!("{}: {}, {}", model.title, model.detail, speech::size_label(model.file.bytes)))
        .collect();
    let label_refs: Vec<&str> = labels.iter().map(String::as_str).collect();
    let selected = speech::models().iter().position(|model| model.id == current.id).unwrap_or(0);
    let model_row = adw::ComboRow::builder()
        .title("Model")
        .model(&gtk4::StringList::new(&label_refs))
        .selected(selected as u32)
        .build();
    group.add(&model_row);

    let chosen = Rc::new(Cell::new(current.file));
    let (download_row, refresh) = download_row(ctx, dialog, "Download", chosen.clone());
    group.add(&download_row);
    {
        let ctx = ctx.clone();
        let dialog = dialog.downgrade();
        model_row.connect_selected_notify(move |row| {
            let Some(model) = speech::models().get(row.selected() as usize) else {
                return;
            };
            if !ctx.set_synced_field(SPEECH_MODEL, serde_json::Value::from(model.id)) {
                if let Some(dialog) = dialog.upgrade() {
                    dialog.add_toast(adw::Toast::new(SAVE_FAILED));
                }
                return;
            }
            chosen.set(model.file);
            refresh();
        });
    }

    let mut tags: Vec<&str> = vec![AUTO_LANGUAGE];
    tags.extend(LANGUAGES.iter().map(|(tag, _)| *tag));
    let mut names: Vec<&str> = vec![AUTOMATIC];
    names.extend(LANGUAGES.iter().map(|(_, name)| *name));
    let chosen_tag = fields.speech_language();
    let language_selected = tags.iter().position(|tag| Some(*tag) == chosen_tag.as_deref()).unwrap_or(0);
    let language_row = adw::ComboRow::builder()
        .title("Language")
        .model(&gtk4::StringList::new(&names))
        .selected(language_selected as u32)
        .build();
    {
        let ctx = ctx.clone();
        let dialog = dialog.downgrade();
        language_row.connect_selected_notify(move |row| {
            let Some(tag) = tags.get(row.selected() as usize) else {
                return;
            };
            if !ctx.set_synced_field(SPEECH_LANGUAGE, serde_json::Value::from(*tag))
                && let Some(dialog) = dialog.upgrade()
            {
                dialog.add_toast(adw::Toast::new(SAVE_FAILED));
            }
        });
    }
    group.add(&language_row);
    group
}

/// A row that shows whether a file is on this computer and fetches it. The file can change; the returned function
/// shows the state of the current one again.
pub fn download_row(
    ctx: &AppContext,
    dialog: &adw::Dialog,
    button_label: &str,
    file: Rc<Cell<ModelFile>>,
) -> (adw::ActionRow, Rc<dyn Fn()>) {
    let row = adw::ActionRow::builder().title("Model file").build();
    let button = gtk4::Button::with_label(button_label);
    button.set_valign(gtk4::Align::Center);
    row.add_suffix(&button);
    let busy = Rc::new(Cell::new(false));

    let refresh: Rc<dyn Fn()> = {
        let row = row.clone();
        let button = button.clone();
        let file = file.clone();
        let busy = busy.clone();
        Rc::new(move || {
            let file = file.get();
            let here = file.is_downloaded();
            if !busy.get() {
                row.set_subtitle(&if here {
                    "On this computer".to_string()
                } else {
                    format!("Not downloaded, {}", speech::size_label(file.bytes))
                });
            }
            button.set_visible(!here);
            button.set_sensitive(!busy.get());
        })
    };
    refresh();

    {
        let ctx = ctx.clone();
        let dialog = dialog.downgrade();
        let refresh = refresh.clone();
        let row = row.clone();
        button.connect_clicked(move |_| {
            let file = file.get();
            busy.set(true);
            refresh();
            let progress = Arc::new(AtomicU64::new(0));
            let finished = Rc::new(Cell::new(false));
            {
                let progress = progress.clone();
                let finished = finished.clone();
                let row = row.clone();
                glib::timeout_add_local(Duration::from_millis(PROGRESS_POLL_MILLIS), move || {
                    if finished.get() {
                        return glib::ControlFlow::Break;
                    }
                    let written = progress.load(Ordering::Relaxed);
                    row.set_subtitle(&format!("Downloading, {}%", written * 100 / file.bytes.max(1)));
                    glib::ControlFlow::Continue
                });
            }
            let dialog = dialog.clone();
            let refresh = refresh.clone();
            let busy = busy.clone();
            ctx.download_speech_file(file, progress, move |outcome| {
                finished.set(true);
                busy.set(false);
                if let Err(message) = outcome
                    && let Some(dialog) = dialog.upgrade()
                {
                    dialog.add_toast(adw::Toast::new(&message));
                }
                refresh();
            });
        });
    }
    (row, refresh)
}

fn provider_group(ctx: &AppContext, dialog: &adw::Dialog) -> adw::PreferencesGroup {
    let group = adw::PreferencesGroup::builder().title("Speech provider").build();
    let (on, address, model) = {
        let settings = ctx.settings.borrow();
        (
            settings.speech_provider_on,
            settings.speech_provider_address.clone(),
            settings.speech_provider_model.clone(),
        )
    };
    let switch = adw::SwitchRow::builder()
        .title("Use my provider for speech")
        .subtitle(
            "Dictation and meetings send their audio to your own service. If it fails, this computer's speech model is used when it is downloaded.",
        )
        .active(on)
        .build();
    group.add(&switch);

    let key_row = adw::PasswordEntryRow::new();
    key_row.set_title(if provider::has_key() { KEY_SAVED_TITLE } else { KEY_TITLE });
    key_row.set_show_apply_button(true);
    key_row.set_visible(on);
    let key_entered = Rc::new(Cell::new(false));

    let address_row = adw::EntryRow::builder()
        .title("Address")
        .text(&address)
        .show_apply_button(true)
        .visible(on)
        .build();
    {
        let ctx = ctx.clone();
        let dialog = dialog.downgrade();
        let key_row = key_row.clone();
        let key_entered = key_entered.clone();
        address_row.connect_apply(move |row| {
            let text = row.text().trim().to_string();
            let toast = if text.is_empty() {
                ADDRESS_MISSING
            } else if !provider::is_valid_address(&text) {
                ADDRESS_REJECTED
            } else {
                let host_changed = provider::host_of(&ctx.settings.borrow().speech_provider_address)
                    != provider::host_of(&text);
                ctx.update_settings(|settings| settings.speech_provider_address = text);
                if host_changed && !key_entered.get() && key_row.text().is_empty() && provider::has_key() {
                    let key_row = key_row.downgrade();
                    let dialog = dialog.clone();
                    ctx.save_provider_key(String::new(), move |warning| {
                        if let Some(key_row) = key_row.upgrade() {
                            key_row.set_title(KEY_TITLE);
                        }
                        if let (Some(warning), Some(dialog)) = (warning, dialog.upgrade()) {
                            dialog.add_toast(adw::Toast::new(warning));
                        }
                    });
                }
                SAVED
            };
            if let Some(dialog) = dialog.upgrade() {
                dialog.add_toast(adw::Toast::new(toast));
            }
        });
    }
    group.add(&address_row);

    let model_row = adw::EntryRow::builder()
        .title("Speech model")
        .text(&model)
        .show_apply_button(true)
        .visible(on)
        .build();
    {
        let ctx = ctx.clone();
        let dialog = dialog.downgrade();
        model_row.connect_apply(move |row| {
            let text = row.text().trim().to_string();
            let chosen = if text.is_empty() { DEFAULT_SPEECH_MODEL.to_string() } else { text };
            if row.text().as_str() != chosen {
                row.set_text(&chosen);
            }
            ctx.update_settings(|settings| settings.speech_provider_model = chosen);
            if let Some(dialog) = dialog.upgrade() {
                dialog.add_toast(adw::Toast::new(SAVED));
            }
        });
    }
    group.add(&model_row);

    {
        let ctx = ctx.clone();
        let dialog = dialog.downgrade();
        let key_entered = key_entered.clone();
        key_row.connect_apply(move |row| {
            let key = row.text().trim().to_string();
            if !provider::is_valid_key(&key) {
                if let Some(dialog) = dialog.upgrade() {
                    dialog.add_toast(adw::Toast::new(KEY_REJECTED));
                }
                return;
            }
            row.set_text("");
            key_entered.set(true);
            let weak_row = row.downgrade();
            let dialog = dialog.clone();
            ctx.save_provider_key(key, move |warning| {
                if let Some(row) = weak_row.upgrade() {
                    row.set_title(if provider::has_key() { KEY_SAVED_TITLE } else { KEY_TITLE });
                }
                if let Some(dialog) = dialog.upgrade() {
                    dialog.add_toast(adw::Toast::new(warning.unwrap_or(SAVED)));
                }
            });
        });
    }
    group.add(&key_row);

    {
        let ctx = ctx.clone();
        let address_row = address_row.clone();
        let model_row = model_row.clone();
        let key_row = key_row.clone();
        switch.connect_active_notify(move |row| {
            let on = row.is_active();
            ctx.update_settings(|settings| settings.speech_provider_on = on);
            address_row.set_visible(on);
            model_row.set_visible(on);
            key_row.set_visible(on);
        });
    }
    group
}

fn meetings_group(ctx: &AppContext, dialog: &adw::Dialog) -> adw::PreferencesGroup {
    let group = adw::PreferencesGroup::builder()
        .title("Meetings")
        .description("Without this file every voice on the other side is labelled Them.")
        .build();
    let (row, _) = download_row(ctx, dialog, "Download", Rc::new(Cell::new(speech::diarizer())));
    row.set_title("Tell speakers apart");
    group.add(&row);
    group
}

fn words_group(ctx: &AppContext, dialog: &adw::Dialog) -> adw::PreferencesGroup {
    let group = adw::PreferencesGroup::builder().title("Words").build();
    let fields = ctx.storage.borrow().synced_fields();

    let vocabulary_text = fields
        .vocabulary()
        .iter()
        .map(|entry| match &entry.sounds_like {
            Some(spellings) if !spellings.is_empty() => format!("{} = {}", entry.term, spellings.join(", ")),
            _ => entry.term.clone(),
        })
        .collect::<Vec<_>>()
        .join("\n");
    group.add(&editor_row(
        ctx,
        dialog,
        "Vocabulary",
        "One word per line. Add = and the spellings the engine tends to write.",
        &vocabulary_text,
        VOCABULARY,
        parse_vocabulary,
    ));

    let replacements_text = fields
        .replacements()
        .iter()
        .map(|entry| format!("{} = {}", entry.from, entry.to))
        .collect::<Vec<_>>()
        .join("\n");
    group.add(&editor_row(
        ctx,
        dialog,
        "Word replacements",
        "One per line: the word, =, and what to write instead.",
        &replacements_text,
        REPLACEMENTS,
        parse_replacements,
    ));
    group
}

fn parse_vocabulary(text: &str) -> serde_json::Value {
    let entries: Vec<VocabularyEntry> = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(|line| match line.split_once('=') {
            Some((term, spellings)) => {
                let spellings: Vec<String> = spellings
                    .split(',')
                    .map(str::trim)
                    .filter(|spelling| !spelling.is_empty())
                    .map(str::to_string)
                    .collect();
                VocabularyEntry {
                    term: term.trim().to_string(),
                    sounds_like: (!spellings.is_empty()).then_some(spellings),
                }
            }
            None => VocabularyEntry {
                term: line.to_string(),
                sounds_like: None,
            },
        })
        .collect();
    serde_json::to_value(entries).unwrap_or_default()
}

fn parse_replacements(text: &str) -> serde_json::Value {
    let entries: Vec<WordReplacement> = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .filter_map(|line| line.split_once('='))
        .map(|(from, to)| WordReplacement {
            from: from.trim().to_string(),
            to: to.trim().to_string(),
        })
        .collect();
    serde_json::to_value(entries).unwrap_or_default()
}

/// A row that opens a plain text editor for a list setting, one entry to a line.
fn editor_row(
    ctx: &AppContext,
    dialog: &adw::Dialog,
    title: &str,
    hint: &'static str,
    initial: &str,
    key: &'static str,
    parse: fn(&str) -> serde_json::Value,
) -> adw::ActionRow {
    let count = initial.lines().filter(|line| !line.trim().is_empty()).count();
    let row = adw::ActionRow::builder()
        .title(title)
        .subtitle(count_label(count))
        .activatable(true)
        .build();
    row.add_suffix(&gtk4::Image::from_icon_name("go-next-symbolic"));
    let ctx = ctx.clone();
    let dialog = dialog.downgrade();
    let initial = initial.to_string();
    let title = title.to_string();
    let row_inner = row.clone();
    row.connect_activated(move |_| {
        let Some(dialog) = dialog.upgrade() else {
            return;
        };
        let sheet = adw::Dialog::builder()
            .title(title.as_str())
            .content_width(EDITOR_WIDTH)
            .content_height(EDITOR_HEIGHT)
            .build();
        let body = gtk4::Box::new(gtk4::Orientation::Vertical, EDITOR_MARGIN);
        body.set_margin_top(EDITOR_MARGIN);
        body.set_margin_bottom(EDITOR_MARGIN);
        body.set_margin_start(EDITOR_MARGIN);
        body.set_margin_end(EDITOR_MARGIN);
        let note = gtk4::Label::new(Some(hint));
        note.add_css_class("yank-row-secondary");
        note.set_xalign(0.0);
        note.set_wrap(true);
        body.append(&note);
        let view = gtk4::TextView::builder().wrap_mode(gtk4::WrapMode::WordChar).vexpand(true).build();
        view.buffer().set_text(&initial);
        view.update_property(&[gtk4::accessible::Property::Label(&title)]);
        let scroller = gtk4::ScrolledWindow::builder().vexpand(true).child(&view).build();
        body.append(&scroller);

        let header = adw::HeaderBar::new();
        let save = gtk4::Button::with_label("Save");
        save.add_css_class("suggested-action");
        header.pack_end(&save);
        let wrapper = gtk4::Box::new(gtk4::Orientation::Vertical, 0);
        wrapper.append(&header);
        wrapper.append(&body);
        sheet.set_child(Some(&wrapper));

        let ctx = ctx.clone();
        let toast_target = dialog.clone();
        let row = row_inner.clone();
        let sheet_inner = sheet.downgrade();
        save.connect_clicked(move |_| {
            let buffer = view.buffer();
            let (start, end) = buffer.bounds();
            let text = buffer.text(&start, &end, false).to_string();
            if !ctx.set_synced_field(key, parse(&text)) {
                toast_target.add_toast(adw::Toast::new(LIST_REJECTED));
                return;
            }
            row.set_subtitle(&count_label(text.lines().filter(|line| !line.trim().is_empty()).count()));
            if let Some(sheet) = sheet_inner.upgrade() {
                sheet.close();
            }
        });
        sheet.present(Some(&dialog));
    });
    row
}

fn count_label(count: usize) -> String {
    match count {
        0 => "None".to_string(),
        1 => "1 entry".to_string(),
        n => format!("{n} entries"),
    }
}

fn phones_group(ctx: &AppContext) -> adw::PreferencesGroup {
    let group = adw::PreferencesGroup::new();
    let switch = adw::SwitchRow::builder()
        .title("Let my phones type here")
        .subtitle("Text you speak into a paired phone is typed where the cursor is.")
        .active(ctx.settings.borrow().phones_may_type)
        .build();
    let ctx = ctx.clone();
    switch.connect_active_notify(move |row| {
        let on = row.is_active();
        ctx.update_settings(|settings| settings.phones_may_type = on);
        ctx.follow_focus_for_typing();
        ctx.refresh_lan_service();
    });
    group.add(&switch);
    group
}

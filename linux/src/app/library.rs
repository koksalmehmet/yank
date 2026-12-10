// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The library in Saved: notes, pages and files. Making them, changing them and taking them away.

use super::*;
use crate::atspi;
use crate::meeting::MILLIS_PER_SECOND;
use crate::readable;
use crate::storage::StoredSaved;
use crate::sync::saved::{
    FILE_CONTENT, FILE_TEXT, FileOrigin, KIND_FILE, KIND_NOTE, KIND_PAGE, KIND_VOICE, MAX_NAME_CHARS, MAX_NOTE_BYTES,
    MAX_PAGE_TEXT_BYTES, SavedRecord, TITLE, HAS_TEXT, KEPT, is_web_address,
};
use futures_util::StreamExt;
use serde_json::Value;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;

const PAGE_FETCH_TIMEOUT_SECONDS: u64 = 20;
const PAGE_FETCH_MAX_BYTES: usize = 8 * 1024 * 1024;
const PAGE_REDIRECT_LIMIT: usize = 5;
const PAGE_USER_AGENT: &str = "Yank";
const BYTES_PER_MIB: u64 = 1024 * 1024;
/// The most Yank keeps of one file, as the sync protocol's default file limit.
const MAX_FILE_BYTES: u64 = 256 * BYTES_PER_MIB;
const NOTE_TOO_LONG: &str = "A note holds up to 64 KiB of text";
const NOT_AN_ADDRESS: &str = "That is not a web address";
/// The only file types a synced file opens as directly; any other type is shown in the file manager, as on Windows.
const OPENABLE_EXTENSIONS: [&str; 26] = [
    "png", "jpg", "jpeg", "gif", "bmp", "webp", "heic", "tif", "tiff", "pdf", "txt", "md", "csv", "docx", "xlsx",
    "pptx", "mp3", "m4a", "aac", "wav", "flac", "ogg", "mp4", "mov", "mkv", "webm",
];
/// The file extension for each audio type a voice memo is recorded as.
const VOICE_EXTENSIONS: [(&str, &str); 6] = [
    ("audio/mp4", "m4a"),
    ("audio/aac", "aac"),
    ("audio/mpeg", "mp3"),
    ("audio/ogg", "ogg"),
    ("audio/webm", "webm"),
    ("audio/wav", "wav"),
];
const ANY_EXECUTE_PERMISSION: u32 = 0o111;
const ALREADY_SAVED: &str = "Already in Saved";
const NOTHING_SELECTED: &str = "Select some text first";

/// What a page gave: its title, and its text when it has some a person can read.
struct FetchedPage {
    title: String,
    text: Option<String>,
}

impl AppContext {
    pub(super) fn new_saved_id() -> String {
        hex::encode(random_bytes::<ID_SIZE>())
    }

    /// The device this computer is, as Saved records name the device that made them.
    pub(super) fn saved_device(&self) -> (String, String) {
        let settings = self.settings.borrow();
        (settings.device_id_hex.clone(), settings.device_name.clone())
    }

    /// Tells the sync there is something to send and the panel there is something to show.
    pub(super) fn saved_changed(&self) {
        self.wake_sync();
        self.refresh_clip_history();
    }

    pub fn saved_record(&self, id: &str) -> Option<StoredSaved> {
        match self.storage.borrow().saved(id) {
            Ok(found) => found.filter(|stored| !stored.record.is_deleted()),
            Err(err) => {
                eprintln!("yank: could not read a Saved item: {err}");
                None
            }
        }
    }

    /// The text of a page, as the person reads it.
    pub fn saved_page_text(&self, id: &str) -> Option<String> {
        match self.storage.borrow().saved_file(id, FILE_TEXT) {
            Ok(bytes) => bytes.map(|bytes| String::from_utf8_lossy(&bytes).into_owned()),
            Err(err) => {
                eprintln!("yank: could not read the text of a page: {err}");
                None
            }
        }
    }

    /// Every group name in Saved, snippets and links included, in alphabetical order.
    pub fn saved_groups(&self) -> Vec<String> {
        let storage = self.storage.borrow();
        let mut groups: Vec<String> = storage
            .live_saved()
            .unwrap_or_default()
            .iter()
            .filter_map(SavedRecord::group)
            .chain(
                storage
                    .list_snippets()
                    .unwrap_or_default()
                    .into_iter()
                    .filter_map(|snippet| snippet.group),
            )
            .filter(|group| !group.is_empty())
            .collect();
        groups.sort_by_key(|group| group.to_lowercase());
        groups.dedup_by(|a, b| a.eq_ignore_ascii_case(b));
        groups
    }

    /// A new note with this text. `None` when the text is empty or too long.
    pub fn create_note(&self, text: &str) -> Option<String> {
        if text.trim().is_empty() {
            return None;
        }
        if text.len() > MAX_NOTE_BYTES {
            self.tell(NOTE_TOO_LONG);
            return None;
        }
        let (origin, name) = self.saved_device();
        let id = Self::new_saved_id();
        let record = SavedRecord::note(id.clone(), text, None, now_millis(), Some(&origin), Some(&name));
        if let Err(err) = self.storage.borrow().save_record(&record) {
            eprintln!("yank: could not keep a note: {err}");
            self.tell("Could not keep the note");
            return None;
        }
        self.saved_changed();
        Some(id)
    }

    /// Changes the text of a note. A note that is not in Saved any more is left alone.
    pub fn change_note(&self, id: &str, text: &str) {
        if text.len() > MAX_NOTE_BYTES {
            self.tell(NOTE_TOO_LONG);
            return;
        }
        let Some(mut stored) = self.saved_record(id).filter(|stored| stored.record.kind == KIND_NOTE) else {
            return;
        };
        if stored.record.text() == text {
            return;
        }
        stored.record.set_text(text, now_millis());
        self.keep_saved_record(&stored.record);
    }

    pub fn rename_saved(&self, id: &str, name: &str) {
        let name: String = name.trim().chars().take(MAX_NAME_CHARS).collect();
        let Some(mut stored) = self.saved_record(id) else {
            return;
        };
        if name.is_empty() || stored.record.name() == name {
            return;
        }
        stored.record.set_name(&name, now_millis());
        self.keep_saved_record(&stored.record);
    }

    pub fn move_saved_to_group(&self, id: &str, group: Option<&str>) {
        let Some(mut stored) = self.saved_record(id) else {
            return;
        };
        stored.record.set_group(group, now_millis());
        self.keep_saved_record(&stored.record);
    }

    /// Notes that an item was opened, so that it no longer comes back in "This morning".
    pub fn mark_saved_opened(&self, id: &str) {
        self.mark_saved(id, SavedRecord::mark_opened);
    }

    /// Puts an item aside from "This morning", so that it no longer comes back.
    pub fn dismiss_saved(&self, id: &str) {
        self.mark_saved(id, SavedRecord::mark_dismissed);
    }

    fn mark_saved(&self, id: &str, mark: fn(&mut SavedRecord, i64) -> bool) {
        let Some(mut stored) = self.saved_record(id) else {
            return;
        };
        if !mark(&mut stored.record, now_millis()) {
            return;
        }
        if let Err(err) = self.storage.borrow().save_record(&stored.record) {
            eprintln!("yank: could not note a change to a Saved item: {err}");
            return;
        }
        self.wake_sync();
    }

    pub(super) fn keep_saved_record(&self, record: &SavedRecord) {
        if let Err(err) = self.storage.borrow().save_record(record) {
            eprintln!("yank: could not keep a Saved item: {err}");
            self.tell("Could not keep the change");
            return;
        }
        self.saved_changed();
    }

    /// Takes an item out of Saved. Returns the item as it was, for an undo.
    pub fn delete_saved_item(&self, id: &str) -> Option<SavedRecord> {
        let original = self.saved_record(id)?.record;
        if let Err(err) = self.storage.borrow().delete_saved(id, now_millis()) {
            eprintln!("yank: could not delete a Saved item: {err}");
            self.tell("Could not remove the item");
            return None;
        }
        self.saved_changed();
        Some(original)
    }

    pub fn restore_saved_item(&self, original: &SavedRecord) {
        match self.storage.borrow().restore_saved(original, now_millis()) {
            Ok(true) => self.saved_changed(),
            Ok(false) => self.tell("Undo expired"),
            Err(err) => {
                eprintln!("yank: could not restore a Saved item: {err}");
                self.tell("Could not undo");
            }
        }
    }

    /// Saves text as a note. The same text is not saved twice.
    pub fn save_text_as_note(&self, text: &str) {
        let text = text.trim();
        if text.is_empty() {
            return;
        }
        let live = self.storage.borrow().live_saved().unwrap_or_default();
        if live.iter().any(|record| record.kind == KIND_NOTE && record.text().trim() == text) {
            self.tell(ALREADY_SAVED);
            return;
        }
        if self.create_note(text).is_some() {
            self.tell("Saved as a note");
        }
    }

    /// What the Save key does: saves the selected text, a web address as a page and anything else as a note. With
    /// nothing selected it saves the page of the browser in front.
    /// The selection is read from the primary selection, which every desktop keeps for what is highlighted.
    pub fn save_selection(&self) {
        let Some(display) = gtk4::gdk::Display::default() else {
            return;
        };
        let ctx = self.clone();
        display.primary_clipboard().read_text_async(gio::Cancellable::NONE, move |text| {
            match text {
                Ok(Some(text)) if !text.trim().is_empty() => ctx.save_text(text.as_str()),
                Ok(_) => ctx.save_browser_page(),
                Err(err) => {
                    eprintln!("yank: could not read the selection: {err}");
                    ctx.save_browser_page();
                }
            }
        });
    }

    /// With nothing selected, saves the page open in the browser in front, when accessibility gives its address.
    fn save_browser_page(&self) {
        let ctx = self.clone();
        self.run_background(atspi::focused_browser_address(), move |address| match address {
            Some(address) => ctx.save_address(&address),
            None => ctx.tell(NOTHING_SELECTED),
        });
    }

    /// Saves text: a web address becomes a page, anything else a note.
    fn save_text(&self, text: &str) {
        let text = text.trim();
        if is_web_address(text) {
            self.save_address(text);
        } else {
            self.save_text_as_note(text);
        }
    }

    /// Save on a clip in the panel: a link becomes a page, an image a file, other text a note.
    pub fn save_clip(&self, clip: &ClipItem) {
        if let Some(bytes) = &clip.image_bytes {
            let file_name = format!("Image {}.png", clip.timestamp_ms / MILLIS_PER_SECOND);
            self.save_image(&file_name, bytes);
        } else if let Some(text) = &clip.text_content {
            self.save_text(text);
        }
    }

    fn save_image(&self, file_name: &str, bytes: &[u8]) {
        let file = match self.storage.borrow().write_saved_blob(bytes) {
            Ok(file) => file,
            Err(err) => {
                eprintln!("yank: could not keep an image: {err}");
                self.tell("Could not save the image");
                return;
            }
        };
        let (device, device_name) = self.saved_device();
        self.keep_file(file_name, file, FileOrigin::Save, true, &device, &device_name);
    }

    /// Saves a web page: its address and, when this computer can fetch it, its text. A page that is saved
    /// already is updated instead.
    pub fn save_address(&self, address: &str) {
        let address = address.trim().to_string();
        if !is_web_address(&address) {
            self.tell(NOT_AN_ADDRESS);
            return;
        }
        let ctx = self.clone();
        let shown = address.clone();
        self.run_background(fetch_page(address), move |page| {
            ctx.keep_page(&shown, page);
        });
    }

    fn keep_page(&self, address: &str, page: FetchedPage) {
        let existing = self
            .storage
            .borrow()
            .live_saved()
            .unwrap_or_default()
            .into_iter()
            .find(|record| record.kind == KIND_PAGE && record.address().as_deref() == Some(address));
        let now = now_millis();
        let text_bytes = page.text.as_deref().map(str::as_bytes);
        let blob = match text_bytes.map(|bytes| self.storage.borrow().write_saved_blob(bytes)).transpose() {
            Ok(blob) => blob,
            Err(err) => {
                eprintln!("yank: could not keep the text of a page: {err}");
                self.tell("Could not save the page");
                return;
            }
        };
        let (origin, name) = self.saved_device();
        let mut record = match &existing {
            Some(record) => {
                let mut updated = record.clone();
                updated.set(TITLE, Value::from(page.title.as_str()), now);
                updated.set(HAS_TEXT, Value::Bool(blob.is_some()), now);
                updated
            }
            None => SavedRecord::page(
                Self::new_saved_id(),
                address,
                &page.title,
                blob.is_some(),
                now,
                Some(&origin),
                Some(&name),
            ),
        };
        if record.name().is_empty() {
            record.set_name(address, now);
        }
        let kept = match blob {
            Some(file) => self.storage.borrow().save_record_with_blob(&record, FILE_TEXT, file),
            None => self.storage.borrow().save_record(&record),
        };
        if let Err(err) = kept {
            eprintln!("yank: could not keep a page: {err}");
            self.tell("Could not save the page");
            return;
        }
        self.saved_changed();
        self.tell(match (&existing, record.has_text()) {
            (Some(_), _) => "Page updated",
            (None, true) => "Page saved",
            (None, false) => "Page saved without its text",
        });
    }

    /// Keeps a file. `kept` is true for a file the person saves and false for a file clip, which "Keep clips for"
    /// deletes. A file that is in Saved already is not saved twice.
    pub fn save_file(&self, source: &Path, origin: FileOrigin, kept: bool) {
        let Some(file_name) = source.file_name().map(|name| name.to_string_lossy().into_owned()) else {
            return;
        };
        let limit = self
            .sync_session
            .borrow()
            .as_ref()
            .map(|session| session.server_info.max_file_bytes);
        let size = std::fs::metadata(source).map(|meta| meta.len());
        match (size, limit) {
            (Err(err), _) => {
                self.tell(&format!("Could not read the file: {err}"));
                return;
            }
            (Ok(size), _) if size > MAX_FILE_BYTES => {
                self.tell(&format!("Yank keeps files up to {} MiB", MAX_FILE_BYTES / BYTES_PER_MIB));
                return;
            }
            (Ok(size), Some(limit)) if size > limit => {
                self.tell(&format!("Your server takes files up to {} MiB", limit / BYTES_PER_MIB));
                return;
            }
            _ => {}
        }
        let (device, device_name) = self.saved_device();
        let ctx = self.clone();
        let from = source.to_path_buf();
        let files_dir = Storage::saved_files_dir_for(&database_path());
        self.run_background(
            async move {
                tokio::task::spawn_blocking(move || crate::storage::copy_blob(&files_dir, &from))
                    .await
                    .unwrap_or_else(|err| Err(std::io::Error::other(err)))
            },
            move |copied| match copied {
                Ok(file) => ctx.keep_file(&file_name, file, origin, kept, &device, &device_name),
                Err(err) => {
                    eprintln!("yank: could not copy a file: {err}");
                    ctx.tell("Could not keep the file");
                }
            },
        );
    }

    fn keep_file(
        &self,
        file_name: &str,
        file: crate::storage::LocalFile,
        origin: FileOrigin,
        kept: bool,
        device: &str,
        device_name: &str,
    ) {
        let live = self.storage.borrow().live_saved().unwrap_or_default();
        if let Some(same) = live
            .into_iter()
            .find(|record| record.kind == KIND_FILE && record.sha256().as_deref() == Some(file.sha256.as_str()))
        {
            // The same file is in Saved already. Saving it again keeps a file clip, and changes nothing else.
            if kept && !same.is_kept() {
                self.save_file_clip(&same.id);
                self.tell("Saved");
            } else if kept {
                self.tell(ALREADY_SAVED);
            }
            return;
        }
        let mime = gtk4::gio::content_type_guess(Some(file_name), None).0.to_string();
        let mime = gtk4::gio::content_type_get_mime_type(&mime).map_or_else(String::new, |mime| mime.to_string());
        let record = SavedRecord::file(
            Self::new_saved_id(),
            file_name,
            &mime,
            file.length,
            &file.sha256,
            origin,
            kept,
            now_millis(),
            Some(device),
            Some(device_name),
        );
        if let Err(err) = self.storage.borrow().save_record_with_blob(&record, FILE_CONTENT, file) {
            eprintln!("yank: could not keep a file: {err}");
            self.tell("Could not keep the file");
            return;
        }
        self.saved_changed();
        if kept {
            self.tell("File saved");
        }
    }

    /// Makes a file clip a Saved file, so that "Keep clips for" leaves it alone.
    pub fn save_file_clip(&self, id: &str) {
        let Some(mut stored) = self.saved_record(id) else {
            return;
        };
        stored.record.set(KEPT, Value::Bool(true), now_millis());
        self.keep_saved_record(&stored.record);
    }

    /// Opens a file of Saved in the program the desktop uses for it.
    pub fn open_saved_file(&self, id: &str) {
        let Some(stored) = self.saved_record(id) else {
            return;
        };
        let file_name = saved_file_name(&stored.record);
        let path = match self.storage.borrow().export_saved_file(id, FILE_CONTENT, &file_name) {
            Ok(path) => path,
            Err(message) => {
                self.tell(&message);
                return;
            }
        };
        // A file from another device is never run: one that a desktop would run is shown in its folder instead.
        let (target, shown_in_folder) = if runs_when_opened(&path) {
            (path.parent().unwrap_or(&path).to_path_buf(), true)
        } else {
            (path, false)
        };
        let uri = gio::File::for_path(&target).uri();
        if let Err(err) = gio::AppInfo::launch_default_for_uri(uri.as_str(), gio::AppLaunchContext::NONE) {
            self.tell(&format!("Could not open {file_name}: {err}"));
        } else if shown_in_folder {
            self.tell("Yank does not run programs it received, so its folder is shown");
        }
    }

    /// Opens the address of a saved page in the browser. Only http and https addresses open.
    pub fn open_web_address(address: &str) -> Result<(), String> {
        if !is_web_address(address) {
            return Err(NOT_AN_ADDRESS.to_string());
        }
        gio::AppInfo::launch_default_for_uri(address, gio::AppLaunchContext::NONE)
            .map_err(|err| format!("Could not open the browser: {err}"))
    }

    /// The file of an item under its own name, for dragging it out.
    pub fn exported_saved_file(&self, id: &str) -> Option<PathBuf> {
        let stored = self.saved_record(id)?;
        let file_name = saved_file_name(&stored.record);
        self.storage.borrow().export_saved_file(id, FILE_CONTENT, &file_name).ok()
    }
}

/// The name a file of Saved goes by when it is opened or dragged out. A voice memo is named after its audio type.
fn saved_file_name(record: &SavedRecord) -> String {
    if record.kind == KIND_VOICE {
        let extension = record
            .voice_mime()
            .and_then(|mime| VOICE_EXTENSIONS.iter().find(|(known, _)| *known == mime).map(|(_, extension)| *extension));
        return match extension {
            Some(extension) => format!("{}.{extension}", record.name()),
            None => record.name(),
        };
    }
    record.file_name().unwrap_or_else(|| record.name())
}

/// Whether opening the file might run it: its type is not one of the plain types Yank opens, or it can be executed.
fn runs_when_opened(path: &Path) -> bool {
    let plain_type = path
        .extension()
        .and_then(|extension| extension.to_str())
        .is_some_and(|extension| OPENABLE_EXTENSIONS.iter().any(|openable| extension.eq_ignore_ascii_case(openable)));
    !plain_type
        || path
            .metadata()
            .is_ok_and(|meta| meta.permissions().mode() & ANY_EXECUTE_PERMISSION != 0)
}

/// Fetches a page, and the text a person would read on it. A page that cannot be fetched or read is still saved,
/// under its address.
async fn fetch_page(address: String) -> FetchedPage {
    let fallback = || FetchedPage {
        title: String::new(),
        text: None,
    };
    let client = match reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::limited(PAGE_REDIRECT_LIMIT))
        .timeout(Duration::from_secs(PAGE_FETCH_TIMEOUT_SECONDS))
        .user_agent(PAGE_USER_AGENT)
        .build()
    {
        Ok(client) => client,
        Err(err) => {
            eprintln!("yank: could not prepare to fetch a page: {err}");
            return fallback();
        }
    };
    let response = match client.get(&address).send().await {
        Ok(response) if response.status().is_success() => response,
        Ok(response) => {
            eprintln!("yank: a page answered {}", response.status());
            return fallback();
        }
        Err(err) => {
            eprintln!("yank: could not fetch a page: {err}");
            return fallback();
        }
    };
    let readable_type = response
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .is_none_or(|kind| kind.starts_with("text/html") || kind.starts_with("application/xhtml"));
    if !readable_type {
        return fallback();
    }
    let mut body: Vec<u8> = Vec::new();
    let mut stream = response.bytes_stream();
    while let Some(piece) = stream.next().await {
        let Ok(piece) = piece else {
            return fallback();
        };
        body.extend_from_slice(&piece);
        if body.len() > PAGE_FETCH_MAX_BYTES {
            return fallback();
        }
    }
    let page = readable::extract(&String::from_utf8_lossy(&body));
    let text = (!page.text.is_empty() && page.text.len() as u64 <= MAX_PAGE_TEXT_BYTES).then_some(page.text);
    FetchedPage {
        title: page.title,
        text,
    }
}

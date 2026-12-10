// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The `saved` collection: notes, pages, meetings and files (docs/SYNC-ITEMS.md, "Saved items"). Every key that
//! carries a change time is kept as a JSON value with that time, so a key or a kind this build does not know
//! survives a merge unchanged.

use crate::sync::fields::Field;
use crate::sync::models::to_millis;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::BTreeMap;

pub const KIND_NOTE: &str = "note";
pub const KIND_PAGE: &str = "page";
pub const KIND_MEETING: &str = "meeting";
pub const KIND_FILE: &str = "file";
pub const KIND_VOICE: &str = "voice";

pub const NAME: &str = "name";
pub const KEYWORD: &str = "keyword";
pub const GROUP: &str = "group";
pub const DELETED: &str = "deleted";
pub const TEXT: &str = "text";
pub const RENAMED: &str = "renamed";
pub const ADDRESS: &str = "address";
pub const TITLE: &str = "title";
pub const READ_INDEX: &str = "readIndex";
pub const HAS_TEXT: &str = "hasText";
pub const STARTED_AT: &str = "startedAt";
pub const ENDED_AT: &str = "endedAt";
pub const SPEAKERS: &str = "speakers";
pub const SUMMARY: &str = "summary";
pub const DECISIONS: &str = "decisions";
pub const TODOS: &str = "todos";
const TODO_ID: &str = "id";
const TODO_TEXT: &str = "text";
const TODO_DONE: &str = "done";
const TODO_OWNER: &str = "owner";
const TODO_DUE: &str = "due";
pub const HAS_TRANSCRIPT: &str = "hasTranscript";
pub const HAS_AUDIO: &str = "hasAudio";
pub const KEPT: &str = "kept";
pub const TRANSCRIPT: &str = "transcript";
pub const OPENED_AT: &str = "openedAt";
pub const DISMISSED_AT: &str = "dismissedAt";

const ATTR_DEVICE_ORIGIN: &str = "deviceOrigin";
const ATTR_DEVICE_NAME: &str = "deviceName";
const ATTR_FILE_NAME: &str = "fileName";
const ATTR_TYPE: &str = "type";
const ATTR_SIZE: &str = "size";
const ATTR_SHA256: &str = "sha256";
const ATTR_ORIGIN: &str = "origin";
const ATTR_DURATION_MS: &str = "durationMs";
const ATTR_MIME: &str = "mime";
const KEY_KIND: &str = "kind";
const KEY_CREATED_AT: &str = "createdAt";
const KEY_SAVED: &str = "saved";
const KEY_VALUE: &str = "value";
const KEY_CHANGED_AT: &str = "changedAt";

pub const MAX_NOTE_BYTES: usize = 64 * 1024;
pub const MAX_PAGE_TEXT_BYTES: u64 = 2 * 1024 * 1024;
pub const MAX_TRANSCRIPT_BYTES: u64 = 8 * 1024 * 1024;
pub const MAX_NAME_CHARS: usize = 80;
const MAX_DEVICE_NAME_BYTES: usize = 64;
const MAX_FILE_NAME_CHARS: usize = 255;
const MAX_ADDRESS_CHARS: usize = 2048;
const DEFAULT_NOTE_NAME: &str = "Note";
const DEFAULT_MIME_TYPE: &str = "application/octet-stream";

/// The names a record's files go by in the envelope.
pub const FILE_TEXT: &str = "text";
pub const FILE_TRANSCRIPT: &str = "transcript";
pub const FILE_CONTENT: &str = "content";

/// Where a file came from, as the record's `origin` says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileOrigin {
    Shelf,
    Copy,
    Share,
    Save,
}

impl FileOrigin {
    fn wire(self) -> &'static str {
        match self {
            Self::Shelf => "shelf",
            Self::Copy => "copy",
            Self::Share => "share",
            Self::Save => "save",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Speaker {
    pub id: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Todo {
    pub id: String,
    pub text: String,
    pub done: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub owner: Option<String>,
    /// The day it is due, in milliseconds since 1970 at 12:00 local time of the device that wrote it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub due: Option<i64>,
}

impl Todo {
    /// A to-do as written in a record. It needs only an `id` and a `text`, both strings; anything else that is
    /// missing or of the wrong type counts as not set. `None` when it lacks either.
    fn from_value(element: &Value) -> Option<Self> {
        let object = element.as_object()?;
        Some(Self {
            id: object.get(TODO_ID)?.as_str()?.to_string(),
            text: object.get(TODO_TEXT)?.as_str()?.to_string(),
            done: object.get(TODO_DONE).and_then(Value::as_bool).unwrap_or(false),
            owner: object.get(TODO_OWNER).and_then(Value::as_str).map(str::to_string),
            due: object.get(TODO_DUE).and_then(Value::as_i64).map(to_millis),
        })
    }
}

/// What a record holds that this build does not read, kept so that a rewrite loses nothing.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct Extras {
    /// Keys beside `saved` in the item.
    #[serde(default)]
    pub item: Map<String, Value>,
    /// Keys beside `value` and `changedAt` inside a field, by the field's key.
    #[serde(default)]
    pub nested: BTreeMap<String, Map<String, Value>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SavedRecord {
    /// 32 lowercase hex digits.
    pub id: String,
    /// The kind as written. A kind this build does not know is kept and shown nowhere.
    pub kind: String,
    pub created_at_ms: i64,
    pub fields: BTreeMap<String, Field>,
    /// Keys that never change: the origin, and a file's name, type, size, hash and origin.
    pub attributes: BTreeMap<String, Value>,
    #[serde(default)]
    pub extras: Extras,
}

impl SavedRecord {
    fn new(id: String, kind: &str, name: &str, now_ms: i64, device_origin: Option<&str>, device_name: Option<&str>) -> Self {
        let mut attributes = BTreeMap::new();
        if let Some(origin) = device_origin {
            attributes.insert(ATTR_DEVICE_ORIGIN.to_string(), Value::from(origin));
        }
        if let Some(device) = device_name {
            let mut shortened = device.to_string();
            while shortened.len() > MAX_DEVICE_NAME_BYTES {
                shortened.pop();
            }
            attributes.insert(ATTR_DEVICE_NAME.to_string(), Value::from(shortened));
        }
        let mut record = Self {
            id,
            kind: kind.to_string(),
            created_at_ms: now_ms,
            fields: BTreeMap::new(),
            attributes,
            extras: Extras::default(),
        };
        record.put(NAME, Value::from(name), now_ms);
        record.put(KEYWORD, Value::Null, now_ms);
        record.put(GROUP, Value::Null, now_ms);
        record.put(DELETED, Value::Bool(false), now_ms);
        record
    }

    pub fn note(id: String, text: &str, name: Option<&str>, now_ms: i64, device_origin: Option<&str>, device_name: Option<&str>) -> Self {
        let mut record = Self::new(
            id,
            KIND_NOTE,
            &name.map_or_else(|| derived_name(text), str::to_string),
            now_ms,
            device_origin,
            device_name,
        );
        record.put(TEXT, Value::from(text), now_ms);
        record.put(RENAMED, Value::Bool(name.is_some()), now_ms);
        record
    }

    pub fn page(
        id: String,
        address: &str,
        title: &str,
        has_text: bool,
        now_ms: i64,
        device_origin: Option<&str>,
        device_name: Option<&str>,
    ) -> Self {
        let name = if title.is_empty() { address } else { title };
        let mut record = Self::new(id, KIND_PAGE, name, now_ms, device_origin, device_name);
        record.put(ADDRESS, Value::from(address), now_ms);
        record.put(TITLE, Value::from(title), now_ms);
        record.put(READ_INDEX, Value::from(0), now_ms);
        record.put(HAS_TEXT, Value::Bool(has_text), now_ms);
        record
    }

    pub fn meeting(id: String, name: &str, started_at_ms: i64, now_ms: i64, device_origin: Option<&str>, device_name: Option<&str>) -> Self {
        let mut record = Self::new(id, KIND_MEETING, name, now_ms, device_origin, device_name);
        record.put(STARTED_AT, Value::from(started_at_ms), now_ms);
        record.put(ENDED_AT, Value::Null, now_ms);
        record.put(SPEAKERS, Value::Array(Vec::new()), now_ms);
        record.put(SUMMARY, Value::from(""), now_ms);
        record.put(DECISIONS, Value::Array(Vec::new()), now_ms);
        record.put(TODOS, Value::Array(Vec::new()), now_ms);
        record.put(HAS_TRANSCRIPT, Value::Bool(false), now_ms);
        record.put(HAS_AUDIO, Value::Bool(false), now_ms);
        record
    }

    /// `sha256` is 64 lowercase hex digits of the file. `kept` is true for a Saved file and false for a file clip.
    #[allow(clippy::too_many_arguments)]
    pub fn file(
        id: String,
        file_name: &str,
        mime_type: &str,
        size: u64,
        sha256: &str,
        origin: FileOrigin,
        kept: bool,
        now_ms: i64,
        device_origin: Option<&str>,
        device_name: Option<&str>,
    ) -> Self {
        let mut record = Self::new(id, KIND_FILE, file_name, now_ms, device_origin, device_name);
        let short_name: String = file_name.chars().take(MAX_FILE_NAME_CHARS).collect();
        record.attributes.insert(ATTR_FILE_NAME.to_string(), Value::from(short_name));
        let mime = if mime_type.is_empty() { DEFAULT_MIME_TYPE } else { mime_type };
        record.attributes.insert(ATTR_TYPE.to_string(), Value::from(mime));
        record.attributes.insert(ATTR_SIZE.to_string(), Value::from(size));
        record.attributes.insert(ATTR_SHA256.to_string(), Value::from(sha256));
        record.attributes.insert(ATTR_ORIGIN.to_string(), Value::from(origin.wire()));
        record.put(KEPT, Value::Bool(kept), now_ms);
        record
    }

    // Reading

    /// Whether this build shows the record's kind. A kind it does not know is kept untouched.
    pub fn is_known_kind(&self) -> bool {
        matches!(self.kind.as_str(), KIND_NOTE | KIND_PAGE | KIND_MEETING | KIND_FILE | KIND_VOICE)
    }

    pub fn is_deleted(&self) -> bool {
        self.bool_field(DELETED).unwrap_or(false)
    }

    pub fn name(&self) -> String {
        self.string_field(NAME).unwrap_or_default()
    }

    pub fn keyword(&self) -> Option<String> {
        self.string_field(KEYWORD)
    }

    pub fn group(&self) -> Option<String> {
        self.string_field(GROUP)
    }

    pub fn text(&self) -> String {
        self.string_field(TEXT).unwrap_or_default()
    }

    pub fn is_renamed(&self) -> bool {
        self.bool_field(RENAMED).unwrap_or(false)
    }

    pub fn address(&self) -> Option<String> {
        self.string_field(ADDRESS)
    }

    pub fn title(&self) -> String {
        self.string_field(TITLE).unwrap_or_default()
    }

    pub fn read_index(&self) -> usize {
        self.integer_field(READ_INDEX)
            .and_then(|index| usize::try_from(index).ok())
            .unwrap_or(0)
    }

    pub fn has_text(&self) -> bool {
        self.bool_field(HAS_TEXT).unwrap_or(false)
    }

    pub fn started_at_ms(&self) -> Option<i64> {
        self.integer_field(STARTED_AT).map(to_millis)
    }

    /// When a meeting began: its start time, or when its record was made for one that has none.
    pub fn meeting_began_ms(&self) -> i64 {
        self.started_at_ms().unwrap_or(self.created_at_ms)
    }

    pub fn ended_at_ms(&self) -> Option<i64> {
        self.integer_field(ENDED_AT).map(to_millis)
    }

    pub fn speakers(&self) -> Vec<Speaker> {
        self.decoded(SPEAKERS).unwrap_or_default()
    }

    pub fn summary(&self) -> String {
        self.string_field(SUMMARY).unwrap_or_default()
    }

    pub fn decisions(&self) -> Vec<String> {
        self.decoded(DECISIONS).unwrap_or_default()
    }

    /// The to-dos that can be read. One that cannot is left out and does not hide the others.
    pub fn todos(&self) -> Vec<Todo> {
        self.field_value(TODOS)
            .and_then(Value::as_array)
            .map(|all| all.iter().filter_map(Todo::from_value).collect())
            .unwrap_or_default()
    }

    /// Ticks one to-do off or back on. Every other element, readable or not, is written back as it was. `false`
    /// when there is no such to-do.
    pub fn set_todo_done(&mut self, todo_id: &str, done: bool, now_ms: i64) -> bool {
        let mut all = match self.field_value(TODOS) {
            Some(Value::Array(all)) => all.clone(),
            _ => return false,
        };
        let Some(element) = all
            .iter_mut()
            .filter_map(Value::as_object_mut)
            .find(|element| element.get(TODO_ID).and_then(Value::as_str) == Some(todo_id))
        else {
            return false;
        };
        element.insert(TODO_DONE.to_string(), Value::Bool(done));
        self.set(TODOS, Value::Array(all), now_ms);
        true
    }

    pub fn has_transcript(&self) -> bool {
        self.bool_field(HAS_TRANSCRIPT).unwrap_or(false)
    }

    pub fn has_audio(&self) -> bool {
        self.bool_field(HAS_AUDIO).unwrap_or(false)
    }

    pub fn file_name(&self) -> Option<String> {
        self.attribute_string(ATTR_FILE_NAME)
    }

    pub fn mime_type(&self) -> Option<String> {
        self.attribute_string(ATTR_TYPE)
    }

    /// How long a voice memo lasts.
    pub fn duration_ms(&self) -> Option<i64> {
        self.attributes.get(ATTR_DURATION_MS).and_then(Value::as_i64)
    }

    /// The audio type a voice memo was recorded as.
    pub fn voice_mime(&self) -> Option<String> {
        self.attribute_string(ATTR_MIME)
    }

    /// The words of a voice memo, written on the device that recorded it.
    pub fn transcript(&self) -> Option<String> {
        self.string_field(TRANSCRIPT)
    }

    /// When the item was first opened on any device, if it ever was.
    pub fn opened_at_ms(&self) -> Option<i64> {
        self.integer_field(OPENED_AT).map(to_millis)
    }

    /// When the item was first put aside from "This morning" on any device, if it ever was.
    pub fn dismissed_at_ms(&self) -> Option<i64> {
        self.integer_field(DISMISSED_AT).map(to_millis)
    }

    /// Notes that the item was opened. Only the first opening is kept. `false` when it was opened before.
    pub fn mark_opened(&mut self, now_ms: i64) -> bool {
        self.mark_once(OPENED_AT, self.opened_at_ms(), now_ms)
    }

    /// Notes that the item was put aside from "This morning". Only the first time is kept. `false` when it was before.
    pub fn mark_dismissed(&mut self, now_ms: i64) -> bool {
        self.mark_once(DISMISSED_AT, self.dismissed_at_ms(), now_ms)
    }

    fn mark_once(&mut self, key: &str, marked: Option<i64>, now_ms: i64) -> bool {
        if marked.is_some() || self.is_deleted() {
            return false;
        }
        self.set(key, Value::from(now_ms), now_ms);
        true
    }

    pub fn size(&self) -> Option<u64> {
        self.attributes.get(ATTR_SIZE).and_then(Value::as_u64)
    }

    pub fn sha256(&self) -> Option<String> {
        self.attribute_string(ATTR_SHA256)
    }

    pub fn origin(&self) -> Option<String> {
        self.attribute_string(ATTR_ORIGIN)
    }

    /// A Saved file stays. A file clip is deleted by "Keep clips for".
    pub fn is_kept(&self) -> bool {
        self.bool_field(KEPT).unwrap_or(false)
    }

    /// A file kept as a clip, not saved.
    pub fn is_file_clip(&self) -> bool {
        self.kind == KIND_FILE && !self.is_kept()
    }

    /// A file clip that "Keep clips for" deletes. One a shelf drop made is exempt.
    pub fn expires_with_clips(&self) -> bool {
        self.is_file_clip() && self.origin().as_deref() != Some(FileOrigin::Shelf.wire())
    }

    /// The files this record carries now. A deleted record names none.
    pub fn file_names(&self) -> Vec<&'static str> {
        if self.is_deleted() {
            return Vec::new();
        }
        match self.kind.as_str() {
            KIND_PAGE if self.has_text() => vec![FILE_TEXT],
            KIND_MEETING => {
                let mut names = Vec::new();
                if self.has_transcript() {
                    names.push(FILE_TRANSCRIPT);
                }
                if self.has_audio() {
                    names.push(FILE_CONTENT);
                }
                names
            }
            KIND_FILE | KIND_VOICE => vec![FILE_CONTENT],
            _ => Vec::new(),
        }
    }

    /// When the record last changed anywhere.
    pub fn newest_change_ms(&self) -> i64 {
        self.fields
            .values()
            .map(|field| field.changed_at)
            .fold(self.created_at_ms, i64::max)
    }

    // Changes

    /// Sets one field. Its time is `now`, or one millisecond after its last change when that is later, so a change
    /// always wins over what it replaces. A deleted record cannot change.
    pub fn set(&mut self, key: &str, value: Value, now_ms: i64) {
        if self.is_deleted() {
            return;
        }
        match self.fields.get_mut(key) {
            Some(current) if current.value == value => {}
            Some(current) => {
                current.changed_at = now_ms.max(current.changed_at.saturating_add(1));
                current.value = value;
            }
            None => self.put(key, value, now_ms),
        }
    }

    pub fn set_name(&mut self, name: &str, now_ms: i64) {
        self.set(NAME, Value::from(name), now_ms);
        if self.kind == KIND_NOTE {
            self.set(RENAMED, Value::Bool(true), now_ms);
        }
    }

    /// Changes a note's text. While the person has not named the note, the name follows the first line.
    pub fn set_text(&mut self, text: &str, now_ms: i64) {
        self.set(TEXT, Value::from(text), now_ms);
        if !self.is_renamed() {
            self.set(NAME, Value::from(derived_name(text)), now_ms);
        }
    }

    pub fn set_group(&mut self, group: Option<&str>, now_ms: i64) {
        let group = normalized_group(group);
        self.set(GROUP, group.map_or(Value::Null, Value::from), now_ms);
    }

    pub fn set_keyword(&mut self, keyword: Option<&str>, now_ms: i64) {
        self.set(KEYWORD, keyword.map_or(Value::Null, Value::from), now_ms);
    }

    /// Deleting keeps every change time and empties the values.
    pub fn delete(&mut self, now_ms: i64) {
        for (key, field) in &mut self.fields {
            if key != DELETED {
                field.value = if key == NAME { Value::from("") } else { Value::Null };
            }
        }
        let changed_at = self
            .fields
            .get(DELETED)
            .map_or(now_ms, |current| now_ms.max(current.changed_at.saturating_add(1)));
        self.fields.insert(
            DELETED.to_string(),
            Field {
                value: Value::Bool(true),
                changed_at,
            },
        );
    }

    /// Undo for a delete: puts back the fields the record had and starts a new generation.
    pub fn restore(&mut self, original: &Self, now_ms: i64) {
        self.fields = original.fields.clone();
        let changed_at = self
            .fields
            .get(DELETED)
            .map_or(now_ms, |current| now_ms.max(current.changed_at.saturating_add(1)));
        self.fields.insert(
            DELETED.to_string(),
            Field {
                value: Value::Bool(false),
                changed_at,
            },
        );
    }

    fn put(&mut self, key: &str, value: Value, now_ms: i64) {
        self.fields.insert(
            key.to_string(),
            Field {
                value,
                changed_at: now_ms,
            },
        );
    }

    // Merging

    /// The record two devices agree on. A delete or an undo starts a new generation, and fields merge only within
    /// one generation: the larger change time wins, and an equal time takes the larger JSON text.
    pub fn reconcile(first: &Self, second: &Self) -> Self {
        let first_deleted = first.generation();
        let second_deleted = second.generation();
        let first_wins = first_deleted.wins_over(&second_deleted) || first_deleted == second_deleted;
        let mut merged = if first_wins { first.clone() } else { second.clone() };
        merged.created_at_ms = first.created_at_ms.min(second.created_at_ms);
        if first_deleted == second_deleted {
            for (key, field) in &second.fields {
                let (kept, source) = match first.fields.get(key) {
                    Some(mine) if mine.wins_over(field) || mine == field => (mine.clone(), first),
                    _ => (field.clone(), second),
                };
                merged.fields.insert(key.clone(), kept);
                match source.extras.nested.get(key) {
                    Some(extra) => merged.extras.nested.insert(key.clone(), extra.clone()),
                    None => merged.extras.nested.remove(key),
                };
            }
            for (key, field) in &first.fields {
                if !merged.fields.contains_key(key) {
                    merged.fields.insert(key.clone(), field.clone());
                    if let Some(extra) = first.extras.nested.get(key) {
                        merged.extras.nested.insert(key.clone(), extra.clone());
                    }
                }
            }
            for (key, value) in first.extras.item.iter().chain(second.extras.item.iter()) {
                merged.extras.item.entry(key.clone()).or_insert_with(|| value.clone());
            }
        }
        for (key, value) in &second.attributes {
            let take_second = first
                .attributes
                .get(key)
                .is_none_or(|mine| canonical(mine).as_bytes() < canonical(value).as_bytes());
            if take_second {
                merged.attributes.insert(key.clone(), value.clone());
            }
        }
        for (key, value) in &first.attributes {
            merged.attributes.entry(key.clone()).or_insert_with(|| value.clone());
        }
        merged
    }

    fn generation(&self) -> Field {
        self.fields.get(DELETED).cloned().unwrap_or(Field {
            value: Value::Bool(false),
            changed_at: self.created_at_ms,
        })
    }

    // The item

    /// The record as the item `{"saved": {...}}`.
    pub fn to_item(&self) -> Value {
        let mut saved = Map::new();
        for (key, value) in &self.attributes {
            saved.insert(key.clone(), value.clone());
        }
        saved.insert(KEY_KIND.to_string(), Value::from(self.kind.clone()));
        saved.insert(KEY_CREATED_AT.to_string(), Value::from(self.created_at_ms));
        for (key, field) in &self.fields {
            let mut body = self.extras.nested.get(key).cloned().unwrap_or_default();
            body.insert(KEY_VALUE.to_string(), field.value.clone());
            body.insert(KEY_CHANGED_AT.to_string(), Value::from(field.changed_at));
            saved.insert(key.clone(), Value::Object(body));
        }
        let mut item = self.extras.item.clone();
        item.insert(KEY_SAVED.to_string(), Value::Object(saved));
        Value::Object(item)
    }

    pub fn from_item(id: &str, item: &Value) -> Result<Self, String> {
        let object = item.as_object().ok_or("a saved item is not an object")?;
        let saved = object
            .get(KEY_SAVED)
            .and_then(Value::as_object)
            .ok_or("the record holds no saved item")?;
        let kind = saved
            .get(KEY_KIND)
            .and_then(Value::as_str)
            .filter(|kind| !kind.is_empty())
            .ok_or("the saved item has no kind")?
            .to_string();
        let created_at_ms = saved
            .get(KEY_CREATED_AT)
            .and_then(Value::as_i64)
            .map(to_millis)
            .ok_or("the saved item has no creation time")?;
        let mut fields = BTreeMap::new();
        let mut attributes = BTreeMap::new();
        let mut nested = BTreeMap::new();
        for (key, value) in saved {
            if key == KEY_KIND || key == KEY_CREATED_AT {
                continue;
            }
            let Some(body) = value.as_object().filter(|body| body.contains_key(KEY_CHANGED_AT)) else {
                attributes.insert(key.clone(), value.clone());
                continue;
            };
            let changed_at = body
                .get(KEY_CHANGED_AT)
                .and_then(Value::as_i64)
                .map(to_millis)
                .ok_or_else(|| format!("the change time of {key} is not a number"))?;
            fields.insert(
                key.clone(),
                Field {
                    value: body.get(KEY_VALUE).cloned().unwrap_or(Value::Null),
                    changed_at,
                },
            );
            let extra: Map<String, Value> = body
                .iter()
                .filter(|(name, _)| *name != KEY_VALUE && *name != KEY_CHANGED_AT)
                .map(|(name, value)| (name.clone(), value.clone()))
                .collect();
            if !extra.is_empty() {
                nested.insert(key.clone(), extra);
            }
        }
        let item_extras: Map<String, Value> = object
            .iter()
            .filter(|(key, _)| *key != KEY_SAVED)
            .map(|(key, value)| (key.clone(), value.clone()))
            .collect();
        Ok(Self {
            id: id.to_string(),
            kind,
            created_at_ms,
            fields,
            attributes,
            extras: Extras {
                item: item_extras,
                nested,
            },
        })
    }

    // Reading helpers

    fn field_value(&self, key: &str) -> Option<&Value> {
        self.fields.get(key).map(|field| &field.value).filter(|value| !value.is_null())
    }

    fn string_field(&self, key: &str) -> Option<String> {
        self.field_value(key).and_then(Value::as_str).map(str::to_string)
    }

    fn bool_field(&self, key: &str) -> Option<bool> {
        self.field_value(key).and_then(Value::as_bool)
    }

    fn integer_field(&self, key: &str) -> Option<i64> {
        self.field_value(key).and_then(Value::as_i64)
    }

    fn decoded<T: serde::de::DeserializeOwned>(&self, key: &str) -> Option<T> {
        serde_json::from_value(self.field_value(key)?.clone()).ok()
    }

    fn attribute_string(&self, key: &str) -> Option<String> {
        self.attributes.get(key).and_then(Value::as_str).map(str::to_string)
    }
}

/// The first non-empty line, cut to the name limit. A note with no text is called "Note".
pub fn derived_name(text: &str) -> String {
    text.lines()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .map_or_else(
            || DEFAULT_NOTE_NAME.to_string(),
            |line| line.chars().take(MAX_NAME_CHARS).collect(),
        )
}

/// The largest index not past `limit` where a character begins, to cut a text to a number of bytes.
pub fn floor_char_boundary(text: &str, limit: usize) -> usize {
    let mut index = limit.min(text.len());
    while !text.is_char_boundary(index) {
        index -= 1;
    }
    index
}

/// An http or https address of the length a page record allows.
pub fn is_web_address(address: &str) -> bool {
    address.chars().count() <= MAX_ADDRESS_CHARS
        && (address.starts_with("https://") || address.starts_with("http://"))
        && !address.contains(char::is_whitespace)
}

/// A group name with its edges trimmed, or none when nothing is left.
pub fn normalized_group(group: Option<&str>) -> Option<String> {
    group.map(str::trim).filter(|group| !group.is_empty()).map(str::to_string)
}

fn canonical(value: &Value) -> String {
    crate::sync::fields::canonical_text(value)
}

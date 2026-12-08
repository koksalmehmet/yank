// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The `notices` collection: short messages between a person's own devices (docs/SYNC-ITEMS.md, "Notices").
//! A notice never changes after it is written, so it has no field clocks.

use serde_json::{Map, Value};

pub const TYPE_KEEP_AWAKE: &str = "keep-awake";
pub const TYPE_TYPED_TEXT: &str = "typed-text";

const MAX_TITLE_CHARS: usize = 64;
const MAX_BODY_CHARS: usize = 240;
const MAX_TYPED_TEXT_CHARS: usize = 4_096;
/// How long an alert stays valid.
const ALERT_LIFETIME_MS: i64 = 24 * 60 * 60 * 1000;
/// How long text sent for typing stays valid, and how old it may be when it is typed.
const TYPED_TEXT_LIFETIME_MS: i64 = 5 * 60 * 1000;
/// How far ahead of this clock a notice's creation time may be before it is not trusted.
const CLOCK_SKEW_MS: i64 = 30 * 1000;
/// A date below this is in seconds, not milliseconds (docs/SYNC-ITEMS.md).
const SECONDS_BELOW: i64 = 100_000_000_000;
const MILLISECONDS_PER_SECOND: i64 = 1000;

const KEY_NOTICE: &str = "notice";
const KEY_DELETED_AT: &str = "deletedAt";

#[derive(Debug, Clone, PartialEq)]
pub struct Notice {
    /// The record id: 32 lowercase hex digits.
    pub id: String,
    /// The type as written. A type this build does not know is kept and ignored.
    pub type_name: String,
    /// The sending device's id as 32 lowercase hex digits.
    pub from: String,
    /// The receiving device's id, or `None` for every device.
    pub to: Option<String>,
    pub created_at_ms: i64,
    pub expires_at_ms: i64,
    pub title: Option<String>,
    pub body: Option<String>,
    pub text: Option<String>,
    pub detail: Option<Value>,
    /// Keys this build does not know, kept so a rewrite loses nothing.
    pub unknown: Map<String, Value>,
}

impl Notice {
    /// An alert for every device. It stays valid for a day.
    pub fn alert(id: String, type_name: &str, from: &str, now_ms: i64) -> Self {
        Self {
            id,
            type_name: type_name.to_string(),
            from: from.to_string(),
            to: None,
            created_at_ms: now_ms,
            expires_at_ms: now_ms + ALERT_LIFETIME_MS,
            title: None,
            body: None,
            text: None,
            detail: None,
            unknown: Map::new(),
        }
    }

    pub fn with_message(mut self, title: &str, body: &str) -> Self {
        self.title = Some(truncated(title, MAX_TITLE_CHARS));
        self.body = Some(truncated(body, MAX_BODY_CHARS));
        self
    }

    pub fn with_detail(mut self, detail: Value) -> Self {
        self.detail = Some(detail);
        self
    }

    pub fn is_expired(&self, now_ms: i64) -> bool {
        self.expires_at_ms <= now_ms
    }

    /// Whether the notice names the device with this id. A notice with no receiver names none.
    pub fn is_addressed_to(&self, device_id_hex: &str) -> bool {
        self.to.as_deref() == Some(device_id_hex)
    }

    /// Whether text sent for typing is fresh enough to type: made no more than 5 minutes ago, not in the
    /// future, and valid for no more than 5 minutes after it was made.
    pub fn is_fresh_typed_text(&self, now_ms: i64) -> bool {
        self.created_at_ms <= now_ms.saturating_add(CLOCK_SKEW_MS)
            && now_ms.saturating_sub(self.created_at_ms) <= TYPED_TEXT_LIFETIME_MS
            && self.expires_at_ms <= self.created_at_ms.saturating_add(TYPED_TEXT_LIFETIME_MS)
            && !self.is_expired(now_ms)
    }
}

/// A notice as the store holds it: live, or deleted for good.
#[derive(Debug, Clone, PartialEq)]
pub enum NoticeEntry {
    Live(Notice),
    Deleted { id: String, at_ms: i64 },
}

impl NoticeEntry {
    pub fn id(&self) -> &str {
        match self {
            Self::Live(notice) => &notice.id,
            Self::Deleted { id, .. } => id,
        }
    }

    /// A deletion wins over the live copy, and the earlier of two deletions stands.
    pub fn reconcile(&self, other: &Self) -> Self {
        match (self, other) {
            (Self::Deleted { id, at_ms: first }, Self::Deleted { at_ms: second, .. }) => Self::Deleted {
                id: id.clone(),
                at_ms: *first.min(second),
            },
            (Self::Deleted { .. }, Self::Live(_)) => self.clone(),
            (Self::Live(_), Self::Deleted { .. }) => other.clone(),
            (Self::Live(_), Self::Live(_)) => self.clone(),
        }
    }

    /// The record's item: `{"deletedAt"}` or `{"notice": {...}}`.
    pub fn to_item(&self) -> Value {
        match self {
            Self::Deleted { at_ms, .. } => {
                let mut object = Map::new();
                object.insert(KEY_DELETED_AT.to_string(), Value::from(*at_ms));
                Value::Object(object)
            }
            Self::Live(notice) => {
                let mut fields = notice.unknown.clone();
                fields.insert("type".to_string(), Value::from(notice.type_name.clone()));
                fields.insert("from".to_string(), Value::from(notice.from.clone()));
                fields.insert("createdAt".to_string(), Value::from(notice.created_at_ms));
                fields.insert("expires".to_string(), Value::from(notice.expires_at_ms));
                for (key, value) in [
                    ("to", &notice.to),
                    ("title", &notice.title),
                    ("body", &notice.body),
                    ("text", &notice.text),
                ] {
                    match value {
                        Some(text) => fields.insert(key.to_string(), Value::from(text.clone())),
                        None => fields.remove(key),
                    };
                }
                match &notice.detail {
                    Some(detail) => fields.insert("detail".to_string(), detail.clone()),
                    None => fields.remove("detail"),
                };
                let mut object = Map::new();
                object.insert(KEY_NOTICE.to_string(), Value::Object(fields));
                Value::Object(object)
            }
        }
    }

    pub fn from_item(id: &str, item: &Value) -> Result<Self, String> {
        let object = item.as_object().ok_or("a notice is not an object")?;
        if let Some(deleted_at) = object.get(KEY_DELETED_AT) {
            if object.contains_key(KEY_NOTICE) {
                return Err("a notice is both live and deleted".to_string());
            }
            let at_ms = deleted_at.as_i64().ok_or("the deletion time is not a number")?;
            return Ok(Self::Deleted {
                id: id.to_string(),
                at_ms,
            });
        }
        let mut fields = match object.get(KEY_NOTICE) {
            Some(Value::Object(fields)) => fields.clone(),
            _ => return Err("the record holds no notice".to_string()),
        };
        let type_name = take_string(&mut fields, "type")?
            .filter(|name| !name.is_empty())
            .ok_or("the notice has no type")?;
        let from = take_string(&mut fields, "from")?.ok_or("the notice has no sender")?;
        let created_at_ms = take_time(&mut fields, "createdAt")?;
        let expires_at_ms = take_time(&mut fields, "expires")?;
        let to = take_string(&mut fields, "to")?;
        let title = take_string(&mut fields, "title")?.map(|text| truncated(&text, MAX_TITLE_CHARS));
        let body = take_string(&mut fields, "body")?.map(|text| truncated(&text, MAX_BODY_CHARS));
        let text = take_string(&mut fields, "text")?.map(|text| truncated(&text, MAX_TYPED_TEXT_CHARS));
        let detail = fields.remove("detail").filter(|detail| !detail.is_null());
        Ok(Self::Live(Notice {
            id: id.to_string(),
            type_name,
            from,
            to,
            created_at_ms,
            expires_at_ms,
            title,
            body,
            text,
            detail,
            unknown: fields,
        }))
    }
}

fn truncated(text: &str, max_chars: usize) -> String {
    text.chars().take(max_chars).collect()
}

/// An optional string key: absent and null read as nothing, any other type is a malformed notice.
fn take_string(fields: &mut Map<String, Value>, key: &str) -> Result<Option<String>, String> {
    match fields.remove(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(text)) => Ok(Some(text)),
        Some(_) => Err(format!("the notice's {key} is not text")),
    }
}

fn take_time(fields: &mut Map<String, Value>, key: &str) -> Result<i64, String> {
    fields
        .remove(key)
        .and_then(|value| value.as_i64())
        .map(|time| {
            if time < SECONDS_BELOW {
                time.saturating_mul(MILLISECONDS_PER_SECOND)
            } else {
                time
            }
        })
        .ok_or_else(|| format!("the notice's {key} is not a time"))
}

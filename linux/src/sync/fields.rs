// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The settings that sync as fields of their own beside the retention choice
//! (docs/SYNC-ITEMS.md, "Settings fields beyond retention"). Each key keeps a value and the time it changed.

use crate::sync::models::to_millis;
use serde::{Deserialize, Serialize};
use serde::de::DeserializeOwned;
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;

pub const VOCABULARY: &str = "vocabulary";
pub const REPLACEMENTS: &str = "replacements";
pub const APP_STYLES: &str = "appStyles";
pub const AUTO_CLEAR_SECONDS: &str = "autoClearSeconds";
pub const CLEAN_LINKS: &str = "cleanLinks";
pub const SPEECH_MODEL: &str = "speechModel";
pub const SPEECH_LANGUAGE: &str = "speechLanguage";
pub const DIGEST: &str = "digest";
/// The `speechLanguage` value that lets the engine pick the language.
pub const AUTO_LANGUAGE: &str = "auto";

/// Every key of the settings record that is a field of its own, as this build knows them.
pub const FIELD_KEYS: [&str; 8] = [
    VOCABULARY,
    REPLACEMENTS,
    APP_STYLES,
    AUTO_CLEAR_SECONDS,
    CLEAN_LINKS,
    SPEECH_MODEL,
    SPEECH_LANGUAGE,
    DIGEST,
];

// Every length below is counted in characters, meaning Unicode code points, on every client.
const MAX_VOCABULARY: usize = 500;
const MAX_REPLACEMENTS: usize = 500;
const MAX_APP_STYLES: usize = 200;
const MAX_SOUNDS_LIKE: usize = 8;
const TERM_CHARS: std::ops::RangeInclusive<usize> = 1..=64;
const SOUNDS_LIKE_CHARS: std::ops::RangeInclusive<usize> = 2..=64;
const FROM_CHARS: std::ops::RangeInclusive<usize> = 1..=128;
const MAX_TO_CHARS: usize = 256;
const APP_CHARS: std::ops::RangeInclusive<usize> = 1..=256;
const MAX_STYLE_NAME_CHARS: usize = 64;
const MODEL_CHARS: std::ops::RangeInclusive<usize> = 1..=64;
const MAX_LANGUAGE_CHARS: usize = 35;
pub const MAX_AUTO_CLEAR_SECONDS: i64 = 3_600;
const MINUTES_PER_DAY: i64 = 1_440;
const DEFAULT_DIGEST_MINUTES: i64 = 480;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VocabularyEntry {
    pub term: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sounds_like: Option<Vec<String>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WordReplacement {
    pub from: String,
    pub to: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum WritingStyle {
    Formal,
    Casual,
    Concise,
    Verbatim,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppStyle {
    pub platform: String,
    pub app: String,
    pub name: String,
    pub style: WritingStyle,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct DigestSetting {
    pub enabled: bool,
    pub minutes: i64,
}

impl DigestSetting {
    /// What a person who never chose gets: on, at 08:00.
    pub const STANDARD: Self = Self {
        enabled: true,
        minutes: DEFAULT_DIGEST_MINUTES,
    };
}

/// The value of one field and when it changed, in milliseconds.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Field {
    pub value: Value,
    pub changed_at: i64,
}

impl Field {
    /// A field object `{"value", "changedAt"}`. Anything else is not a field.
    pub fn parse(raw: &Value) -> Option<Self> {
        let object = raw.as_object()?;
        let changed_at = to_millis(object.get("changedAt")?.as_i64()?);
        Some(Self {
            value: object.get("value").cloned().unwrap_or(Value::Null),
            changed_at,
        })
    }

    pub fn to_value(&self) -> Value {
        json!({ "value": self.value, "changedAt": self.changed_at })
    }

    /// Whether this field replaces `other`: the later change wins, and an equal time takes the larger JSON text.
    pub fn wins_over(&self, other: &Self) -> bool {
        if self.changed_at != other.changed_at {
            return self.changed_at > other.changed_at;
        }
        canonical_text(&self.value).as_bytes() > canonical_text(&other.value).as_bytes()
    }
}

/// The JSON text with sorted keys and no spaces that decides a tie. `serde_json` keeps object keys sorted and
/// writes no spaces, and does not escape a slash.
pub fn canonical_text(value: &Value) -> String {
    serde_json::to_string(value).unwrap_or_default()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OutOfRange;

/// The valid fields this device holds. A value that is the wrong type or outside its range is never held; the
/// sync record keeps it for the next write.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct SyncedFields {
    fields: BTreeMap<String, Field>,
}

impl SyncedFields {
    pub fn from_json(raw: &str) -> Self {
        let Ok(Value::Object(object)) = serde_json::from_str::<Value>(raw) else {
            return Self::default();
        };
        let fields = object
            .iter()
            .filter(|(key, _)| FIELD_KEYS.contains(&key.as_str()))
            .filter_map(|(key, value)| Field::parse(value).map(|field| (key.clone(), field)))
            .filter(|(key, field)| is_valid(key, &field.value))
            .collect();
        Self { fields }
    }

    pub fn to_json(&self) -> String {
        let object: Map<String, Value> = self
            .fields
            .iter()
            .map(|(key, field)| (key.clone(), field.to_value()))
            .collect();
        Value::Object(object).to_string()
    }

    pub fn get(&self, key: &str) -> Option<&Field> {
        self.fields.get(key)
    }

    /// Sets one field. Its time is `now`, or one millisecond after its last change when that is later, so a
    /// change always wins over what it replaces.
    pub fn set(&mut self, key: &str, value: Value, now_ms: i64) -> Result<(), OutOfRange> {
        if !FIELD_KEYS.contains(&key) || !is_valid(key, &value) {
            return Err(OutOfRange);
        }
        let changed_at = match self.fields.get(key) {
            Some(current) if current.value == value => return Ok(()),
            Some(current) => now_ms.max(current.changed_at.saturating_add(1)),
            None => now_ms,
        };
        self.fields.insert(key.to_string(), Field { value, changed_at });
        Ok(())
    }

    /// Takes the valid fields of a settings record that win over what is held. Returns whether anything changed.
    pub fn adopt_remote(&mut self, record: &Map<String, Value>) -> bool {
        let mut changed = false;
        for key in FIELD_KEYS {
            let Some(remote) = record.get(key).and_then(Field::parse) else {
                continue;
            };
            if !is_valid(key, &remote.value) {
                continue;
            }
            let wins = self.fields.get(key).is_none_or(|local| remote.wins_over(local));
            if wins {
                self.fields.insert(key.to_string(), remote);
                changed = true;
            }
        }
        changed
    }

    /// The fields that must be written to the server, against the settings record it holds now: those it lacks
    /// and those this device changed after it.
    pub fn newer_than(&self, record: Option<&Map<String, Value>>) -> Vec<(&String, &Field)> {
        self.fields
            .iter()
            .filter(|(key, field)| {
                let remote = record.and_then(|record| record.get(key.as_str())).and_then(Field::parse);
                remote.is_none_or(|remote| field.wins_over(&remote))
            })
            .collect()
    }

    /// Seconds after a copy when the clipboard is emptied, or `None` when that is off or never chosen.
    pub fn auto_clear_seconds(&self) -> Option<u32> {
        self.typed::<i64>(AUTO_CLEAR_SECONDS)
            .filter(|seconds| (1..=MAX_AUTO_CLEAR_SECONDS).contains(seconds))
            .and_then(|seconds| u32::try_from(seconds).ok())
    }

    pub fn digest(&self) -> DigestSetting {
        self.typed::<DigestSetting>(DIGEST)
            .filter(|digest| (0..MINUTES_PER_DAY).contains(&digest.minutes))
            .unwrap_or(DigestSetting::STANDARD)
    }

    pub fn clean_links(&self) -> bool {
        self.typed::<bool>(CLEAN_LINKS).unwrap_or(true)
    }

    pub fn speech_model(&self) -> Option<String> {
        self.typed(SPEECH_MODEL)
    }

    /// A language tag for the engine, or `None` for "auto" and when none was chosen.
    pub fn speech_language(&self) -> Option<String> {
        self.typed::<String>(SPEECH_LANGUAGE).filter(|tag| tag != AUTO_LANGUAGE)
    }

    pub fn vocabulary(&self) -> Vec<VocabularyEntry> {
        self.typed(VOCABULARY).unwrap_or_default()
    }

    pub fn replacements(&self) -> Vec<WordReplacement> {
        self.typed(REPLACEMENTS).unwrap_or_default()
    }

    pub fn app_styles(&self) -> Vec<AppStyle> {
        self.fields
            .get(APP_STYLES)
            .and_then(|field| decoded_app_styles(&field.value))
            .unwrap_or_default()
    }

    fn typed<T: DeserializeOwned>(&self, key: &str) -> Option<T> {
        let field = self.fields.get(key)?;
        serde_json::from_value(field.value.clone()).ok()
    }
}

/// The entries of an `appStyles` value this build understands. An entry from a newer client, with a style
/// this build does not know, is skipped and not an error. `None` when the value is not a list.
fn decoded_app_styles(value: &Value) -> Option<Vec<AppStyle>> {
    let entries = value.as_array()?;
    Some(
        entries
            .iter()
            .filter_map(|entry| serde_json::from_value::<AppStyle>(entry.clone()).ok())
            .collect(),
    )
}

/// The length of a text in characters, as the contract counts it: Unicode code points.
fn length(text: &str) -> usize {
    text.chars().count()
}

/// Whether a value is allowed for a key, by docs/SYNC-ITEMS.md.
pub fn is_valid(key: &str, value: &Value) -> bool {
    match key {
        VOCABULARY => serde_json::from_value::<Vec<VocabularyEntry>>(value.clone()).is_ok_and(|entries| {
            entries.len() <= MAX_VOCABULARY
                && entries.iter().all(|entry| {
                    TERM_CHARS.contains(&length(&entry.term))
                        && entry.sounds_like.as_ref().is_none_or(|spellings| {
                            spellings.len() <= MAX_SOUNDS_LIKE
                                && spellings
                                    .iter()
                                    .all(|spelling| SOUNDS_LIKE_CHARS.contains(&length(spelling)))
                        })
                })
        }),
        REPLACEMENTS => serde_json::from_value::<Vec<WordReplacement>>(value.clone()).is_ok_and(|entries| {
            entries.len() <= MAX_REPLACEMENTS
                && entries.iter().all(|entry| {
                    FROM_CHARS.contains(&length(&entry.from)) && length(&entry.to) <= MAX_TO_CHARS
                })
        }),
        APP_STYLES => {
            value.as_array().is_some_and(|all| all.len() <= MAX_APP_STYLES)
                && decoded_app_styles(value).is_some_and(|entries| {
                    entries.iter().all(|entry| {
                        !entry.platform.is_empty()
                            && APP_CHARS.contains(&length(&entry.app))
                            && length(&entry.name) <= MAX_STYLE_NAME_CHARS
                    })
                })
        }
        AUTO_CLEAR_SECONDS => value
            .as_i64()
            .is_some_and(|seconds| (0..=MAX_AUTO_CLEAR_SECONDS).contains(&seconds)),
        CLEAN_LINKS => value.is_boolean(),
        SPEECH_MODEL => value.as_str().is_some_and(|model| {
            MODEL_CHARS.contains(&length(model))
                && model
                    .chars()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, '.' | '_' | '-'))
        }),
        SPEECH_LANGUAGE => value
            .as_str()
            .is_some_and(|tag| !tag.is_empty() && length(tag) <= MAX_LANGUAGE_CHARS),
        DIGEST => serde_json::from_value::<DigestSetting>(value.clone())
            .is_ok_and(|digest| (0..MINUTES_PER_DAY).contains(&digest.minutes)),
        _ => false,
    }
}

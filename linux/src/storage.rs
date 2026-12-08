// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::config::{ensure_private_dir, set_private_file_permissions};
use crate::sync::crypto::{FileDescriptor, ID_SIZE, random_bytes};
use crate::sync::notices::NoticeEntry;
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use std::collections::{BTreeMap, HashSet};
use std::io::Cursor;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

mod notices_store;
mod saved_store;
mod synced_fields;

pub use notices_store::DirtyNotice;
pub use saved_store::{LocalFile, PulledSaved, StoredSaved, copy_blob};

const MERGE_BUMP_MS: i64 = 10;
const SQLITE_BUSY_TIMEOUT_MS: i64 = 5000;
const THUMB_MAX_EDGE_PX: u32 = 32;
const CLIP_UNDO_MS: i64 = 10_000;
const SCRUB_CLIP: &str = "text_content = NULL, image_bytes = NULL, image_thumb = NULL,
    source_app = NULL, source_address = NULL, source_changed_at_ms = NULL, source_extras_json = NULL,
    ocr_text = NULL, search_index = NULL, ai_tags_json = '[]', ai_title = NULL, ai_enriched_at_ms = NULL,
    pinned = 0, bookmarked = 0, tags_json = '[]', is_truncated = 0, original_size_bytes = NULL,
    has_rich_content = 0, has_rich_file = 0, device_origin = '', remote_extras_json = NULL";
const CLIP_SYNC_SCOPE: &str = "COALESCE(NULLIF(account_scope, ''), upload_scope, ?1) = ?1";
const ACTIVE_SYNC_SCOPE: &str = "(SELECT value FROM sync_state WHERE key = 'active_account_scope')";
const DISCARD_CLIP_LOCALLY: &str = "(?2 = 0 OR (remote_position IS NULL AND upload_scope IS NULL)
    OR COALESCE(NULLIF(account_scope, ''), upload_scope) !=
       (SELECT value FROM sync_state WHERE key = 'active_account_scope'))";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClipKind {
    Text,
    Link,
    Color,
    Code,
    Image,
}

impl ClipKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Text => "text",
            Self::Link => "link",
            Self::Color => "color",
            Self::Code => "code",
            Self::Image => "image",
        }
    }

    pub fn from_db(value: &str) -> Self {
        match value {
            "link" => Self::Link,
            "color" => Self::Color,
            "code" => Self::Code,
            "image" => Self::Image,
            _ => Self::Text,
        }
    }

    pub fn classify_text(text: &str) -> Self {
        let trimmed = text.trim();
        if detect_css_color(trimmed).is_some() {
            return Self::Color;
        }
        if is_link_text(trimmed) {
            return Self::Link;
        }
        if looks_like_code(trimmed) {
            return Self::Code;
        }
        Self::Text
    }
}

#[derive(Debug, Clone)]
pub struct ClipItem {
    pub id: String,
    pub kind: ClipKind,
    pub text_content: Option<String>,
    pub image_bytes: Option<Vec<u8>>,
    pub image_thumb: Option<Vec<u8>>,
    pub source_app: Option<String>,
    pub source_address: Option<String>,
    pub source_changed_at_ms: Option<i64>,
    pub source_extras: Option<serde_json::Map<String, serde_json::Value>>,
    pub timestamp_ms: i64,
    pub modified_at_ms: i64,
    pub pinned: bool,
    pub pinned_at_ms: i64,
    pub bookmarked: bool,
    pub bookmarked_at_ms: i64,
    pub tags: Vec<String>,
    pub tags_at_ms: i64,
    pub ocr_text: Option<String>,
    pub search_index: Option<String>,
    pub ai_tags: Vec<String>,
    pub ai_title: Option<String>,
    pub ai_enriched_at_ms: Option<i64>,
    pub is_truncated: bool,
    pub original_size_bytes: Option<i64>,
    pub has_rich_content: bool,
    pub has_rich_file: bool,
    pub device_origin: String,
    pub remote_files: BTreeMap<String, FileDescriptor>,
    pub remote_extras: Option<serde_json::Map<String, serde_json::Value>>,
    pub remote_position: Option<u64>,
    pub deleted_at_ms: Option<i64>,
    pub needs_sync: bool,
    pub account_scope: Option<String>,
}

impl ClipItem {
    pub fn new_text(text: String, source_app: Option<String>, device_origin: String) -> Self {
        let now = now_millis();
        let kind = ClipKind::classify_text(&text);
        Self {
            id: hex::encode(random_bytes::<ID_SIZE>()),
            kind,
            text_content: Some(text),
            image_bytes: None,
            image_thumb: None,
            source_app,
            source_address: None,
            source_changed_at_ms: None,
            source_extras: None,
            timestamp_ms: now,
            modified_at_ms: now,
            pinned: false,
            pinned_at_ms: now,
            bookmarked: false,
            bookmarked_at_ms: now,
            tags: Vec::new(),
            tags_at_ms: now,
            ocr_text: None,
            search_index: None,
            ai_tags: Vec::new(),
            ai_title: None,
            ai_enriched_at_ms: None,
            is_truncated: false,
            original_size_bytes: None,
            has_rich_content: false,
            has_rich_file: false,
            device_origin,
            remote_files: BTreeMap::new(),
            remote_extras: None,
            remote_position: None,
            deleted_at_ms: None,
            needs_sync: true,
            account_scope: None,
        }
    }

    pub fn new_image(bytes: Vec<u8>, source_app: Option<String>, device_origin: String) -> Self {
        let now = now_millis();
        let size = bytes.len() as i64;
        Self {
            id: hex::encode(random_bytes::<ID_SIZE>()),
            kind: ClipKind::Image,
            text_content: None,
            image_bytes: Some(bytes),
            image_thumb: None,
            source_app,
            source_address: None,
            source_changed_at_ms: None,
            source_extras: None,
            timestamp_ms: now,
            modified_at_ms: now,
            pinned: false,
            pinned_at_ms: now,
            bookmarked: false,
            bookmarked_at_ms: now,
            tags: Vec::new(),
            tags_at_ms: now,
            ocr_text: None,
            search_index: None,
            ai_tags: Vec::new(),
            ai_title: None,
            ai_enriched_at_ms: None,
            is_truncated: false,
            original_size_bytes: Some(size),
            has_rich_content: false,
            has_rich_file: false,
            device_origin,
            remote_files: BTreeMap::new(),
            remote_extras: None,
            remote_position: None,
            deleted_at_ms: None,
            needs_sync: true,
            account_scope: None,
        }
    }

    pub fn tombstone(id: String, deleted_at_ms: i64, remote_position: Option<u64>) -> Self {
        Self {
            id,
            kind: ClipKind::Text,
            text_content: None,
            image_bytes: None,
            image_thumb: None,
            source_app: None,
            source_address: None,
            source_changed_at_ms: None,
            source_extras: None,
            timestamp_ms: deleted_at_ms,
            modified_at_ms: deleted_at_ms,
            pinned: false,
            pinned_at_ms: deleted_at_ms,
            bookmarked: false,
            bookmarked_at_ms: deleted_at_ms,
            tags: Vec::new(),
            tags_at_ms: deleted_at_ms,
            ocr_text: None,
            search_index: None,
            ai_tags: Vec::new(),
            ai_title: None,
            ai_enriched_at_ms: None,
            is_truncated: false,
            original_size_bytes: None,
            has_rich_content: false,
            has_rich_file: false,
            device_origin: String::new(),
            remote_files: BTreeMap::new(),
            remote_extras: None,
            remote_position,
            deleted_at_ms: Some(deleted_at_ms),
            needs_sync: false,
            account_scope: None,
        }
    }

    pub fn is_deleted(&self) -> bool {
        self.deleted_at_ms.is_some()
    }

    pub fn is_protected(&self) -> bool {
        self.pinned || self.bookmarked || !self.tags.is_empty()
    }

    fn protection_clock_ms(&self) -> i64 {
        let mut best = i64::MIN;
        if self.pinned {
            best = best.max(self.pinned_at_ms);
        }
        if self.bookmarked {
            best = best.max(self.bookmarked_at_ms);
        }
        if !self.tags.is_empty() {
            best = best.max(self.tags_at_ms);
        }
        best
    }

    pub fn delete_outranks_live(deleted_at_ms: i64, live: &Self) -> bool {
        if live.timestamp_ms > deleted_at_ms {
            return false;
        }
        !(live.is_protected() && live.protection_clock_ms() > deleted_at_ms)
    }

    /// Reconciles `self` (local) with `remote` using Yank's exact per-field and deletion merge rules.
    pub fn merge_with(&self, remote: &Self) -> Self {
        let max_remote_pos = max_option_u64(self.remote_position, remote.remote_position);
        let merged_scope = remote.account_scope.clone().or_else(|| self.account_scope.clone());

        match (self.deleted_at_ms, remote.deleted_at_ms) {
            (Some(local_del), Some(remote_del)) => {
                let winner = if remote.modified_at_ms >= self.modified_at_ms {
                    remote
                } else {
                    self
                };
                let mut out = winner.clone();
                let newest_del = local_del.max(remote_del);
                out.deleted_at_ms = Some(newest_del);
                out.modified_at_ms = self.modified_at_ms.max(remote.modified_at_ms).max(newest_del);
                out.remote_position = max_remote_pos;
                out.account_scope = merged_scope;
                out.remote_files = if !self.remote_files.is_empty() {
                    self.remote_files.clone()
                } else {
                    remote.remote_files.clone()
                };
                out
            }
            (Some(del_at), None) => {
                Self::merge_live_and_tombstone(remote, self, del_at, max_remote_pos, merged_scope)
            }
            (None, Some(del_at)) => {
                Self::merge_live_and_tombstone(self, remote, del_at, max_remote_pos, merged_scope)
            }
            (None, None) => Self::merge_two_live(self, remote, max_remote_pos, merged_scope),
        }
    }

    fn merge_live_and_tombstone(
        live: &Self,
        dead: &Self,
        deleted_at_ms: i64,
        max_remote_pos: Option<u64>,
        merged_scope: Option<String>,
    ) -> Self {
        if Self::delete_outranks_live(deleted_at_ms, live) {
            let mut out = dead.clone();
            let lifted = deleted_at_ms.max(live.modified_at_ms).max(dead.modified_at_ms);
            out.deleted_at_ms = Some(lifted);
            out.modified_at_ms = lifted;
            out.text_content = None;
            out.image_bytes = None;
            out.image_thumb = None;
            out.source_app = None;
            out.source_address = None;
            out.ocr_text = None;
            out.search_index = None;
            out.ai_tags.clear();
            out.ai_title = None;
            out.ai_enriched_at_ms = None;
            out.has_rich_content = false;
            out.has_rich_file = false;
            out.pinned = false;
            out.bookmarked = false;
            out.tags.clear();
            out.remote_position = max_remote_pos;
            out.account_scope = merged_scope;
            out.remote_files = if !live.remote_files.is_empty() {
                live.remote_files.clone()
            } else {
                dead.remote_files.clone()
            };
            out
        } else {
            let mut out = live.clone();
            out.remote_position = max_remote_pos;
            out.account_scope = merged_scope;
            out
        }
    }

    fn merge_two_live(
        local: &Self,
        remote: &Self,
        max_remote_pos: Option<u64>,
        merged_scope: Option<String>,
    ) -> Self {
        let (winner, loser) = if local.modified_at_ms > remote.modified_at_ms {
            (local, remote)
        } else {
            (remote, local)
        };

        let pick_clock = |local_clock: i64, remote_clock: i64| -> (&Self, i64) {
            if local_clock > remote_clock {
                (local, local_clock)
            } else if remote_clock > local_clock {
                (remote, remote_clock)
            } else if local.modified_at_ms > remote.modified_at_ms {
                (local, local_clock)
            } else {
                (remote, remote_clock)
            }
        };

        let (pin_src, pin_clock) = pick_clock(local.pinned_at_ms, remote.pinned_at_ms);
        let (bm_src, bm_clock) = pick_clock(local.bookmarked_at_ms, remote.bookmarked_at_ms);
        let (tag_src, tag_clock) = pick_clock(local.tags_at_ms, remote.tags_at_ms);

        let mut merged = winner.clone();
        merged.pinned = pin_src.pinned;
        merged.pinned_at_ms = pin_clock;
        merged.bookmarked = bm_src.bookmarked;
        merged.bookmarked_at_ms = bm_clock;
        merged.tags = tag_src.tags.clone();
        merged.tags_at_ms = tag_clock;
        merged.timestamp_ms = local.timestamp_ms.max(remote.timestamp_ms);

        let ai_src = match (local.ai_enriched_at_ms, remote.ai_enriched_at_ms) {
            (Some(l), Some(r)) => {
                if l >= r {
                    local
                } else {
                    remote
                }
            }
            (Some(_), None) => local,
            (None, Some(_)) => remote,
            (None, None) => winner,
        };
        merged.ai_tags = ai_src.ai_tags.clone();
        merged.ai_title = ai_src.ai_title.clone();
        merged.ai_enriched_at_ms = ai_src.ai_enriched_at_ms;

        let src_winner = Self::choose_source(local, remote, winner);
        merged.source_address = src_winner.source_address.clone();
        merged.source_changed_at_ms = src_winner.source_changed_at_ms;
        merged.source_extras = src_winner.source_extras.clone();

        if merged.text_content.is_none() {
            merged.text_content = loser.text_content.clone();
        }
        if merged.image_bytes.is_none() {
            merged.image_bytes = loser.image_bytes.clone();
            if merged.image_thumb.is_none() {
                merged.image_thumb = loser.image_thumb.clone();
            }
        }
        if merged.source_app.is_none() {
            merged.source_app = loser.source_app.clone();
        }
        if merged.ocr_text.is_none() {
            merged.ocr_text = loser.ocr_text.clone();
        }
        if merged.search_index.is_none() {
            merged.search_index = loser.search_index.clone();
        }
        if merged.device_origin.is_empty() && !loser.device_origin.is_empty() {
            merged.device_origin = loser.device_origin.clone();
        }
        merged.has_rich_content = local.has_rich_content || remote.has_rich_content;
        merged.has_rich_file = local.has_rich_file || remote.has_rich_file;

        let mut merged_files = loser.remote_files.clone();
        for (slot, desc) in &winner.remote_files {
            merged_files.insert(slot.clone(), desc.clone());
        }
        merged.remote_files = merged_files;

        if merged.remote_extras.is_none() {
            merged.remote_extras = loser.remote_extras.clone();
        }

        let changed_from_winner = merged.pinned != winner.pinned
            || merged.bookmarked != winner.bookmarked
            || merged.tags != winner.tags
            || merged.timestamp_ms != winner.timestamp_ms
            || merged.pinned_at_ms != winner.pinned_at_ms
            || merged.bookmarked_at_ms != winner.bookmarked_at_ms
            || merged.tags_at_ms != winner.tags_at_ms;
        if changed_from_winner {
            merged.modified_at_ms = local.modified_at_ms.max(remote.modified_at_ms) + MERGE_BUMP_MS;
        }

        merged.remote_position = max_remote_pos;
        merged.account_scope = merged_scope;
        merged
    }

fn choose_source<'a>(local: &'a ClipItem, remote: &'a ClipItem, winner: &'a ClipItem) -> &'a ClipItem {
    match (local.source_changed_at_ms, remote.source_changed_at_ms) {
        (Some(l), Some(r)) if l > r => local,
        (Some(l), Some(r)) if r > l => remote,
        (Some(_), Some(_)) => Self::choose_equal_clock_source(local, remote),
        (Some(_), None) => local,
        (None, Some(_)) => remote,
        (None, None) => winner,
    }
}

fn source_address_bytes(address: &Option<String>) -> Option<&[u8]> {
    match address.as_deref() {
        Some(text) if !text.is_empty() => Some(text.as_bytes()),
        _ => None,
    }
}

fn choose_equal_clock_source<'a>(local: &'a ClipItem, remote: &'a ClipItem) -> &'a ClipItem {
    match (
        Self::source_address_bytes(&local.source_address),
        Self::source_address_bytes(&remote.source_address),
    ) {
        (None, Some(_)) => local,
        (Some(_), None) => remote,
        (left, right) => {
            let left_bytes = left.unwrap_or(b"");
            let right_bytes = right.unwrap_or(b"");
            match left_bytes.cmp(right_bytes) {
                std::cmp::Ordering::Greater => local,
                std::cmp::Ordering::Less => remote,
                std::cmp::Ordering::Equal => {
                    let left_extras = Self::source_extras_bytes(&local.source_extras);
                    let right_extras = Self::source_extras_bytes(&remote.source_extras);
                    if left_extras > right_extras {
                        local
                    } else {
                        remote
                    }
                }
            }
        }
    }
}

fn source_extras_bytes(extras: &Option<serde_json::Map<String, serde_json::Value>>) -> Vec<u8> {
    match extras {
        Some(map) if !map.is_empty() => serde_json::to_vec(map).unwrap_or_default(),
        _ => Vec::new(),
    }
}

    pub fn display_title(&self) -> String {
        if self.kind == ClipKind::Image {
            let size_label = self
                .image_bytes
                .as_ref()
                .map(|b| format_bytes(b.len()))
                .or_else(|| {
                    self.original_size_bytes
                        .map(|n| format_bytes(n.max(0) as usize))
                })
                .unwrap_or_else(|| "Image".to_string());
            return match &self.source_app {
                Some(app) => format!("Image from {app} ({size_label})"),
                None => format!("Image ({size_label})"),
            };
        }
        let raw = self.text_content.as_deref().unwrap_or("").trim();
        let first = raw
            .lines()
            .find(|line| !line.trim().is_empty())
            .map(str::trim)
            .unwrap_or("Empty clip");
        truncate_chars(first, 110)
    }

    pub fn swatch_color(&self) -> Option<String> {
        if self.kind != ClipKind::Color {
            return None;
        }
        detect_css_color(self.text_content.as_deref()?.trim())
    }
}

/// A text item syncs as a snippet record and a link item as a quicklink record.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SavedKind {
    Text,
    Link,
}

impl SavedKind {
    pub fn collection(self) -> &'static str {
        match self {
            Self::Text => "snippets",
            Self::Link => "quicklinks",
        }
    }

    pub fn of_collection(collection: &str) -> Option<Self> {
        match collection {
            "snippets" => Some(Self::Text),
            "quicklinks" => Some(Self::Link),
            _ => None,
        }
    }

    fn to_db(self) -> i32 {
        match self {
            Self::Text => 0,
            Self::Link => 1,
        }
    }

    fn from_db(value: i32) -> Self {
        if value == 1 { Self::Link } else { Self::Text }
    }

    /// A link is one word with a scheme and "://" that forms an address. Anything else is text.
    pub fn of_content(content: &str) -> Self {
        let trimmed = content.trim();
        let is_address = trimmed.split_once("://").is_some_and(|(scheme, rest)| {
            !scheme.is_empty()
                && scheme.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'))
                && !rest.is_empty()
                && !trimmed.chars().any(char::is_whitespace)
        });
        if is_address { Self::Link } else { Self::Text }
    }
}

#[derive(Debug, Clone)]
pub struct SnippetItem {
    pub id: String,
    pub kind: SavedKind,
    pub created_at_ms: i64,
    pub title: String,
    pub title_changed_at_ms: i64,
    pub keyword: Option<String>,
    pub keyword_changed_at_ms: i64,
    pub group: Option<String>,
    pub group_changed_at_ms: i64,
    pub content: String,
    pub content_changed_at_ms: i64,
    pub deleted: bool,
    pub deleted_changed_at_ms: i64,
    pub remote_position: Option<u64>,
    pub needs_sync: bool,
    pub account_scope: Option<String>,
    pub remote_extras: Option<serde_json::Map<String, serde_json::Value>>,
}

impl SnippetItem {
    pub fn new(title: String, keyword: Option<String>, content: String) -> Self {
        let now = now_millis();
        let clean_kw = keyword
            .map(|k| k.trim().trim_start_matches(';').to_string())
            .filter(|k| !k.is_empty());
        let kind = SavedKind::of_content(&content);
        let content = if kind == SavedKind::Link { content.trim().to_string() } else { content };
        Self {
            id: hex::encode(random_bytes::<ID_SIZE>()),
            kind,
            created_at_ms: now,
            title,
            title_changed_at_ms: now,
            keyword: clean_kw,
            keyword_changed_at_ms: now,
            group: None,
            group_changed_at_ms: now,
            content,
            content_changed_at_ms: now,
            deleted: false,
            deleted_changed_at_ms: now,
            remote_position: None,
            needs_sync: true,
            account_scope: None,
            remote_extras: None,
        }
    }

    pub fn newest_change_ms(&self) -> i64 {
        self.created_at_ms
            .max(self.title_changed_at_ms)
            .max(self.keyword_changed_at_ms)
            .max(self.group_changed_at_ms)
            .max(self.content_changed_at_ms)
            .max(self.deleted_changed_at_ms)
    }

    /// A link always opens. Text items written before links existed that hold a web address with a blank open too.
    pub fn opens_address(&self) -> bool {
        self.kind == SavedKind::Link
            || (self.content.contains("{query}")
                && (self.content.starts_with("https://") || self.content.starts_with("http://")))
    }

    pub fn merge_with(&self, remote: &Self) -> Self {
        let remote_del_wins = if self.deleted_changed_at_ms != remote.deleted_changed_at_ms {
            remote.deleted_changed_at_ms > self.deleted_changed_at_ms
        } else {
            !self.deleted && remote.deleted
        };

        let mut merged = if remote_del_wins {
            remote.clone()
        } else {
            self.clone()
        };
        merged.created_at_ms = self.created_at_ms.min(remote.created_at_ms);
        merged.kind = remote.kind;

        if self.deleted == remote.deleted
            && self.deleted_changed_at_ms == remote.deleted_changed_at_ms
        {
            if field_remote_wins(
                self.title_changed_at_ms,
                remote.title_changed_at_ms,
                self.title.as_bytes() < remote.title.as_bytes(),
            ) {
                merged.title = remote.title.clone();
                merged.title_changed_at_ms = remote.title_changed_at_ms;
            } else {
                merged.title = self.title.clone();
                merged.title_changed_at_ms = self.title_changed_at_ms;
            }

            let kw_less = match (&self.keyword, &remote.keyword) {
                (None, Some(_)) => true,
                (Some(a), Some(b)) => a.as_bytes() < b.as_bytes(),
                _ => false,
            };
            if field_remote_wins(
                self.keyword_changed_at_ms,
                remote.keyword_changed_at_ms,
                kw_less,
            ) {
                merged.keyword = remote.keyword.clone();
                merged.keyword_changed_at_ms = remote.keyword_changed_at_ms;
            } else {
                merged.keyword = self.keyword.clone();
                merged.keyword_changed_at_ms = self.keyword_changed_at_ms;
            }

            let group_less = match (&self.group, &remote.group) {
                (None, Some(_)) => true,
                (Some(a), Some(b)) => a.as_bytes() < b.as_bytes(),
                _ => false,
            };
            if field_remote_wins(self.group_changed_at_ms, remote.group_changed_at_ms, group_less) {
                merged.group = remote.group.clone();
                merged.group_changed_at_ms = remote.group_changed_at_ms;
            } else {
                merged.group = self.group.clone();
                merged.group_changed_at_ms = self.group_changed_at_ms;
            }

            if field_remote_wins(
                self.content_changed_at_ms,
                remote.content_changed_at_ms,
                self.content.as_bytes() < remote.content.as_bytes(),
            ) {
                merged.content = remote.content.clone();
                merged.content_changed_at_ms = remote.content_changed_at_ms;
            } else {
                merged.content = self.content.clone();
                merged.content_changed_at_ms = self.content_changed_at_ms;
            }
        }

        merged.remote_position = max_option_u64(self.remote_position, remote.remote_position);
        merged.account_scope = remote
            .account_scope
            .clone()
            .or_else(|| self.account_scope.clone());
        if merged.remote_extras.is_none() {
            merged.remote_extras = if remote_del_wins {
                self.remote_extras.clone()
            } else {
                remote.remote_extras.clone()
            };
        }
        merged
    }
}

fn field_remote_wins(local_at: i64, remote_at: i64, local_precedes_remote: bool) -> bool {
    if local_at != remote_at {
        remote_at > local_at
    } else {
        local_precedes_remote
    }
}

#[derive(Debug, Clone)]
pub struct ItemUsage {
    pub item_key: String,
    pub use_count: u64,
    pub last_used_ms: i64,
}

#[derive(Debug, Clone)]
pub struct StoredDevice {
    pub name: String,
    pub platform: String,
}

#[derive(Debug, Clone)]
pub struct SyncRetryRecord {
    pub collection: String,
    pub id: String,
    pub position: u64,
    pub reason: String,
}

#[derive(Debug, Clone)]
pub struct ClaimedPairingOffer {
    pub request_hash_hex: String,
    pub response_b64: String,
    pub expires_at: u64,
}

pub struct Storage {
    conn: Connection,
    /// Where the files of Saved records are kept.
    files_dir: PathBuf,
}

impl Storage {
    pub fn open(path: &Path) -> Result<Self, rusqlite::Error> {
        if let Some(parent) = path.parent()
            && let Err(err) = ensure_private_dir(parent)
        {
            eprintln!("yank: could not enforce private data directory permissions: {err}");
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            if !path.exists() {
                let _ = std::fs::OpenOptions::new()
                    .create(true)
                    .truncate(false)
                    .write(true)
                    .mode(0o600)
                    .open(path);
            }
            let _ = set_private_file_permissions(path);
        }

        let conn = Connection::open(path)?;
        conn.execute_batch(&format!(
            "
            PRAGMA busy_timeout = {SQLITE_BUSY_TIMEOUT_MS};
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA secure_delete = ON;
            CREATE TABLE IF NOT EXISTS clips (
                id TEXT PRIMARY KEY,
                kind TEXT NOT NULL,
                text_content TEXT,
                image_bytes BLOB,
                image_thumb BLOB,
                source_app TEXT,
                source_extras_json TEXT,
                source_address TEXT,
                source_changed_at_ms INTEGER,
                timestamp_ms INTEGER NOT NULL,
                modified_at_ms INTEGER NOT NULL,
                pinned INTEGER NOT NULL DEFAULT 0,
                pinned_at_ms INTEGER NOT NULL DEFAULT 0,
                bookmarked INTEGER NOT NULL DEFAULT 0,
                bookmarked_at_ms INTEGER NOT NULL DEFAULT 0,
                tags_json TEXT NOT NULL DEFAULT '[]',
                tags_at_ms INTEGER NOT NULL DEFAULT 0,
                ocr_text TEXT,
                search_index TEXT,
                ai_tags_json TEXT NOT NULL DEFAULT '[]',
                ai_title TEXT,
                ai_enriched_at_ms INTEGER,
                is_truncated INTEGER NOT NULL DEFAULT 0,
                original_size_bytes INTEGER,
                has_rich_content INTEGER NOT NULL DEFAULT 0,
                has_rich_file INTEGER NOT NULL DEFAULT 0,
                device_origin TEXT NOT NULL DEFAULT '',
                remote_files_json TEXT,
                remote_extras_json TEXT,
                remote_position INTEGER,
                deleted_at_ms INTEGER,
                undo_until_ms INTEGER,
                needs_sync INTEGER NOT NULL DEFAULT 0,
                account_scope TEXT,
                upload_scope TEXT,
                explicit_delete INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_clips_order ON clips(deleted_at_ms, pinned DESC, timestamp_ms DESC);

            CREATE TABLE IF NOT EXISTS snippets (
                id TEXT PRIMARY KEY,
                created_at_ms INTEGER NOT NULL DEFAULT 0,
                title TEXT NOT NULL,
                title_changed_at_ms INTEGER NOT NULL DEFAULT 0,
                keyword TEXT,
                keyword_changed_at_ms INTEGER NOT NULL DEFAULT 0,
                group_name TEXT,
                group_changed_at_ms INTEGER NOT NULL DEFAULT 0,
                kind INTEGER NOT NULL DEFAULT 0,
                content TEXT NOT NULL,
                content_changed_at_ms INTEGER NOT NULL DEFAULT 0,
                updated_at_ms INTEGER NOT NULL DEFAULT 0,
                deleted INTEGER NOT NULL DEFAULT 0,
                deleted_changed_at_ms INTEGER NOT NULL DEFAULT 0,
                remote_position INTEGER,
                needs_sync INTEGER NOT NULL DEFAULT 0,
                account_scope TEXT,
                remote_extras_json TEXT
            );

            CREATE TABLE IF NOT EXISTS usage (
                item_key TEXT PRIMARY KEY,
                use_count INTEGER NOT NULL DEFAULT 0,
                last_used_ms INTEGER NOT NULL DEFAULT 0,
                pinned INTEGER NOT NULL DEFAULT 0,
                alias TEXT,
                custom_key TEXT,
                top_hit_query TEXT
            );

            CREATE TABLE IF NOT EXISTS sync_state (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS devices (
                id_hex TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                platform TEXT NOT NULL,
                changed_at INTEGER NOT NULL,
                account_scope TEXT NOT NULL DEFAULT ''
            );

            CREATE TABLE IF NOT EXISTS clip_files_to_delete (
                account_scope TEXT NOT NULL,
                id TEXT NOT NULL,
                clip_id TEXT NOT NULL,
                PRIMARY KEY (account_scope, id)
            );

            CREATE TABLE IF NOT EXISTS sync_retries (
                account_scope TEXT NOT NULL,
                collection TEXT NOT NULL,
                id TEXT NOT NULL,
                position INTEGER NOT NULL,
                reason TEXT NOT NULL,
                PRIMARY KEY (account_scope, collection, id)
            );

            CREATE TABLE IF NOT EXISTS pairing_offers (
                pairing_id_hex TEXT PRIMARY KEY,
                account_scope TEXT NOT NULL,
                expires_at INTEGER NOT NULL,
                request_hash_hex TEXT NOT NULL,
                response_b64 TEXT NOT NULL
            );
            {notices_schema}
            {saved_schema}
            ",
            notices_schema = notices_store::SCHEMA,
            saved_schema = saved_store::SCHEMA,
        ))?;

        migrate_schema(&conn)?;
        restrict_sqlite_sidecar_files(path);
        Ok(Self {
            conn,
            files_dir: Self::saved_files_dir_for(path),
        })
    }

    pub fn upsert_clip(&self, clip: &ClipItem) -> Result<(), rusqlite::Error> {
        upsert_clip_conn(&self.conn, clip)
    }

    pub fn latest_live_clip(&self) -> Result<Option<ClipItem>, rusqlite::Error> {
        let mut stmt = self.conn.prepare(&format!(
            "SELECT {CLIP_COLUMNS}
             FROM clips
             WHERE deleted_at_ms IS NULL
             ORDER BY timestamp_ms DESC
             LIMIT 1"
        ))?;
        stmt.query_row([], row_to_clip).optional()
    }

    pub fn list_live_clips_page(
        &self,
        limit: usize,
        offset: usize,
    ) -> Result<(Vec<ClipItem>, bool), rusqlite::Error> {
        let fetch = limit.saturating_add(1) as i64;
        let columns = clip_list_columns();
        let mut stmt = self.conn.prepare(&format!(
            "SELECT {columns}
             FROM clips
             WHERE deleted_at_ms IS NULL
             ORDER BY pinned DESC, timestamp_ms DESC
             LIMIT ?1 OFFSET ?2"
        ))?;
        let rows = stmt.query_map(params![fetch, offset as i64], row_to_clip)?;
        let mut items = Vec::new();
        for row in rows {
            items.push(row?);
        }
        let has_more = items.len() > limit;
        if has_more {
            items.truncate(limit);
        }
        Ok((items, has_more))
    }

    pub fn search_live_clips(
        &self,
        raw_filter: &str,
        limit: usize,
        offset: usize,
    ) -> Result<(Vec<ClipItem>, bool), rusqlite::Error> {
        let trimmed = raw_filter.trim();
        if trimmed.is_empty() {
            return self.list_live_clips_page(limit, offset);
        }
        let lower = trimmed.to_ascii_lowercase();
        let fetch = limit.saturating_add(1) as i64;
        let columns = clip_list_columns();

        let (sql, pattern) = if let Some(app_query) = lower.strip_prefix('@') {
            (
                format!(
                    "SELECT {columns}
                     FROM clips
                     WHERE deleted_at_ms IS NULL
                       AND LOWER(COALESCE(source_app, '')) LIKE ?1 ESCAPE '\\'
                     ORDER BY pinned DESC, timestamp_ms DESC
                     LIMIT ?2 OFFSET ?3"
                ),
                like_contains(app_query),
            )
        } else if let Some(tag_query) = lower.strip_prefix('#') {
            (
                format!(
                    "SELECT {columns}
                     FROM clips
                     WHERE deleted_at_ms IS NULL
                       AND LOWER(tags_json) LIKE ?1 ESCAPE '\\'
                     ORDER BY pinned DESC, timestamp_ms DESC
                     LIMIT ?2 OFFSET ?3"
                ),
                like_contains(tag_query),
            )
        } else {
            (
                format!(
                    "SELECT {columns}
                     FROM clips
                     WHERE deleted_at_ms IS NULL
                       AND (
                           LOWER(COALESCE(text_content, '')) LIKE ?1 ESCAPE '\\'
                           OR LOWER(COALESCE(source_app, '')) LIKE ?1 ESCAPE '\\'
                           OR LOWER(COALESCE(ocr_text, '')) LIKE ?1 ESCAPE '\\'
                           OR LOWER(COALESCE(search_index, '')) LIKE ?1 ESCAPE '\\'
                           OR LOWER(COALESCE(ai_title, '')) LIKE ?1 ESCAPE '\\'
                           OR LOWER(COALESCE(ai_tags_json, '')) LIKE ?1 ESCAPE '\\'
                           OR (kind = 'image' AND 'image' LIKE ?1 ESCAPE '\\')
                       )
                     ORDER BY pinned DESC, timestamp_ms DESC
                     LIMIT ?2 OFFSET ?3"
                ),
                like_contains(&lower),
            )
        };

        let mut stmt = self.conn.prepare(&sql)?;
        let rows = stmt.query_map(params![pattern, fetch, offset as i64], row_to_clip)?;
        let mut items = Vec::new();
        for row in rows {
            let clip = row?;
            if let Some(tag_query) = lower.strip_prefix('#')
                && !clip
                    .tags
                    .iter()
                    .any(|t| t.to_ascii_lowercase().contains(tag_query))
            {
                continue;
            }
            items.push(clip);
        }
        let has_more = items.len() > limit;
        if has_more {
            items.truncate(limit);
        }
        Ok((items, has_more))
    }

    pub fn get_clip(&self, id: &str) -> Result<Option<ClipItem>, rusqlite::Error> {
        get_clip_conn(&self.conn, id)
    }

    pub fn set_clip_pinned(&self, id: &str, pinned: bool) -> Result<(), rusqlite::Error> {
        let now = now_millis();
        self.conn.execute(
            "UPDATE clips
             SET pinned = ?2,
                 pinned_at_ms = MAX(?3, pinned_at_ms + 1),
                 modified_at_ms = MAX(?3, modified_at_ms + 1),
                 needs_sync = 1
             WHERE id = ?1 AND deleted_at_ms IS NULL",
            params![id, i32::from(pinned), now],
        )?;
        Ok(())
    }

    pub fn mark_clip_deleted(&self, id: &str) -> Result<bool, rusqlite::Error> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        let now = now_millis();
        let deadline = now.saturating_add(CLIP_UNDO_MS);
        let changed = tx.execute(
            "UPDATE clips
             SET deleted_at_ms = MAX(?2, timestamp_ms, modified_at_ms, pinned_at_ms, bookmarked_at_ms, tags_at_ms),
                 undo_until_ms = ?3, explicit_delete = 1
             WHERE id = ?1 AND deleted_at_ms IS NULL",
            params![id, now, deadline],
        )?;
        if changed != 0 {
            tx.execute(
                "UPDATE clips SET undo_until_ms = ?2 WHERE undo_until_ms > ?1",
                params![now, deadline],
            )?;
        }
        tx.commit()?;
        Ok(changed != 0)
    }

    pub fn pending_clip_undo(&self) -> Result<(i64, Option<i64>), rusqlite::Error> {
        self.conn.query_row(
            "SELECT COUNT(*), MAX(undo_until_ms) FROM clips WHERE undo_until_ms > ?1",
            params![now_millis()],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
    }

    pub fn restore_clips(&self) -> Result<usize, rusqlite::Error> {
        let requested_at = now_millis();
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        let restored = tx.execute(
            "UPDATE clips SET deleted_at_ms = NULL, undo_until_ms = NULL, explicit_delete = 0
             WHERE undo_until_ms > ?1",
            params![requested_at],
        )?;
        tx.commit()?;
        Ok(restored)
    }

    pub fn next_clip_delete_deadline(&self) -> Result<Option<i64>, rusqlite::Error> {
        self.conn.query_row("SELECT MIN(undo_until_ms) FROM clips", [], |row| row.get(0))
    }

    pub fn finalize_expired_clip_deletes(
        &self,
        sync_configured: bool,
    ) -> Result<usize, rusqlite::Error> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        let now = now_millis();
        let discarded = tx.execute(
            &format!("DELETE FROM clips
             WHERE deleted_at_ms IS NOT NULL AND (undo_until_ms IS NULL OR undo_until_ms <= ?1)
               AND {DISCARD_CLIP_LOCALLY}"),
            params![now, sync_configured],
        )?;
        let finalized = tx.execute(
            &format!("UPDATE clips SET {SCRUB_CLIP}, undo_until_ms = NULL, needs_sync = 1,
                           deleted_at_ms = MAX(?1, deleted_at_ms),
                           modified_at_ms = MAX(?1, modified_at_ms, deleted_at_ms)
                      WHERE undo_until_ms <= ?1"),
            params![now],
        )?;
        if !sync_configured {
            tx.execute("DELETE FROM clip_files_to_delete", [])?;
        }
        tx.commit()?;
        Ok(discarded + finalized)
    }

    pub fn checkpoint_clip_deletions(&self) -> Result<bool, rusqlite::Error> {
        self.conn.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| {
            Ok(row.get::<_, i32>(0)? == 0)
        })
    }

    pub fn clear_all_clips(&self) -> Result<usize, rusqlite::Error> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        let now = now_millis();
        let discarded = tx.execute(
            "DELETE FROM clips WHERE (deleted_at_ms IS NULL OR undo_until_ms IS NOT NULL)
               AND remote_position IS NULL AND upload_scope IS NULL",
            [],
        )?;
        let tombstoned = tx.execute(
            &format!("UPDATE clips SET {SCRUB_CLIP}, explicit_delete = 1, needs_sync = 1, undo_until_ms = NULL,
                           deleted_at_ms = MAX(?1, timestamp_ms, modified_at_ms, pinned_at_ms, bookmarked_at_ms, tags_at_ms, COALESCE(deleted_at_ms, ?1)),
                           modified_at_ms = MAX(?1, timestamp_ms, modified_at_ms, pinned_at_ms, bookmarked_at_ms, tags_at_ms, COALESCE(deleted_at_ms, ?1))
                      WHERE deleted_at_ms IS NULL OR undo_until_ms IS NOT NULL"),
            params![now],
        )?;
        tx.commit()?;
        Ok(discarded + tombstoned)
    }

    pub fn count_clips_older_than(&self, cutoff_ms: i64) -> Result<usize, rusqlite::Error> {
        self.conn.query_row(
            "SELECT COUNT(*)
             FROM clips
             WHERE pinned = 0
               AND bookmarked = 0
               AND (tags_json IS NULL OR tags_json = '[]' OR tags_json = '')
               AND deleted_at_ms IS NULL
               AND timestamp_ms < ?1",
            params![cutoff_ms],
            |row| row.get::<_, i64>(0),
        )
        .map(|n| n.max(0) as usize)
    }

    pub fn prune_older_than(&self, cutoff_ms: i64, sync_configured: bool) -> Result<usize, rusqlite::Error> {
        let tx = self.conn.unchecked_transaction()?;
        let deleted_local = tx.execute(
            &format!("DELETE FROM clips
             WHERE pinned = 0
               AND bookmarked = 0
               AND (tags_json IS NULL OR tags_json = '[]' OR tags_json = '')
               AND deleted_at_ms IS NULL
               AND {DISCARD_CLIP_LOCALLY}
               AND timestamp_ms < ?1"),
            params![cutoff_ms, sync_configured],
        )?;
        // Age retention dates each synced tombstone at the clip's own timestamp, so a remote protection can still win.
        let tombstoned_synced = tx.execute(
            &format!("UPDATE clips
             SET deleted_at_ms = timestamp_ms,
                 modified_at_ms = MAX(modified_at_ms, timestamp_ms) + 1,
                 {SCRUB_CLIP},
                 needs_sync = 1
             WHERE pinned = 0
               AND bookmarked = 0
               AND (tags_json IS NULL OR tags_json = '[]' OR tags_json = '')
               AND deleted_at_ms IS NULL
               AND (remote_position IS NOT NULL OR upload_scope IS NOT NULL)
               AND timestamp_ms < ?1"),
            params![cutoff_ms],
        )?;
        tx.commit()?;
        Ok(deleted_local + tombstoned_synced)
    }

    pub fn next_expirable_timestamp_ms(&self) -> Result<Option<i64>, rusqlite::Error> {
        self.conn
            .query_row(
                "SELECT MIN(timestamp_ms)
                 FROM clips
                 WHERE pinned = 0
                   AND bookmarked = 0
                   AND (tags_json IS NULL OR tags_json = '[]' OR tags_json = '')
                   AND deleted_at_ms IS NULL",
                [],
                |row| row.get::<_, Option<i64>>(0),
            )
    }

    pub fn list_dirty_clip_ids(&self, scope: &str) -> Result<Vec<String>, rusqlite::Error> {
        let mut stmt = self.conn.prepare(&format!(
            "SELECT id FROM clips WHERE needs_sync = 1 AND undo_until_ms IS NULL
               AND {CLIP_SYNC_SCOPE} AND {ACTIVE_SYNC_SCOPE} = ?1
             ORDER BY modified_at_ms ASC"
        ))?;
        stmt.query_map(params![scope], |row| row.get(0))?.collect()
    }

    pub fn clip_for_upload(&self, scope: &str, id: &str) -> Result<Option<ClipItem>, rusqlite::Error> {
        self.conn.query_row(
            &format!("SELECT {CLIP_COLUMNS} FROM clips WHERE id = ?2 AND needs_sync = 1
                       AND undo_until_ms IS NULL AND {CLIP_SYNC_SCOPE} AND {ACTIVE_SYNC_SCOPE} = ?1"),
            params![scope, id],
            row_to_clip,
        ).optional()
    }

    pub fn claim_clip_upload(
        &self,
        scope: &str,
        clip: &ClipItem,
    ) -> Result<Option<bool>, rusqlite::Error> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        let claim = tx.query_row(
            &format!("SELECT remote_position IS NULL AND upload_scope IS NULL AND deleted_at_ms IS NULL
                      FROM clips WHERE id = ?2 AND modified_at_ms = ?3 AND remote_position IS ?4
                        AND deleted_at_ms IS ?5 AND undo_until_ms IS NULL AND needs_sync = 1
                        AND {CLIP_SYNC_SCOPE} AND {ACTIVE_SYNC_SCOPE} = ?1"),
            params![
                scope,
                clip.id,
                clip.modified_at_ms,
                clip.remote_position.map(sqlite_position).transpose()?,
                clip.deleted_at_ms,
            ],
            |row| row.get::<_, bool>(0),
        ).optional()?;
        if claim == Some(true) {
            tx.execute("UPDATE clips SET upload_scope = ?1 WHERE id = ?2", params![scope, clip.id])?;
        }
        tx.commit()?;
        Ok(claim)
    }

    pub fn release_clip_upload(&self, scope: &str, id: &str) -> Result<(), rusqlite::Error> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        tx.execute(
            "DELETE FROM clips WHERE id = ?2 AND upload_scope = ?1 AND remote_position IS NULL
               AND deleted_at_ms IS NOT NULL AND undo_until_ms IS NULL",
            params![scope, id],
        )?;
        tx.execute(
            "UPDATE clips SET upload_scope = NULL
             WHERE id = ?2 AND upload_scope = ?1 AND remote_position IS NULL",
            params![scope, id],
        )?;
        tx.commit()
    }

    pub fn acknowledge_live_clip(
        &self,
        scope: &str,
        clip: &ClipItem,
        position: u64,
        files: &BTreeMap<String, FileDescriptor>,
    ) -> Result<(), rusqlite::Error> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        if !sync_scope_is_active(&tx, scope)? {
            return Ok(());
        }
        let files_json = serde_json::to_string(files)
            .map_err(|err| rusqlite::Error::ToSqlConversionFailure(Box::new(err)))?;
        let acknowledged = tx.execute(
            "UPDATE clips SET remote_position = ?3, remote_files_json = ?4, account_scope = ?1,
                              upload_scope = NULL,
                              needs_sync = CASE
                                  WHEN modified_at_ms = ?5 AND (deleted_at_ms IS NULL OR undo_until_ms IS NOT NULL)
                                  THEN 0 ELSE needs_sync END
             WHERE id = ?2 AND (account_scope = ?1 OR upload_scope = ?1)
               AND IFNULL(remote_position, 0) < ?3",
            params![scope, clip.id, sqlite_position(position)?, files_json, clip.modified_at_ms],
        )?;
        if acknowledged != 0 {
            queue_clip_file_deletions(
                &tx, scope, &clip.id,
                clip.remote_files.values().filter(|previous| {
                    !files.values().any(|current| current.id == previous.id)
                }),
            )?;
        }
        tx.commit()
    }

    pub fn acknowledge_clip_delete(&self, scope: &str, clip: &ClipItem) -> Result<(), rusqlite::Error> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        if !sync_scope_is_active(&tx, scope)? {
            return Ok(());
        }
        let deleted = tx.execute(
            "DELETE FROM clips WHERE id = ?2 AND account_scope = ?1 AND deleted_at_ms = ?3
               AND remote_position IS ?4 AND undo_until_ms IS NULL",
            params![
                scope,
                clip.id,
                clip.deleted_at_ms,
                clip.remote_position.map(sqlite_position).transpose()?,
            ],
        )?;
        if deleted != 0 {
            queue_clip_file_deletions(&tx, scope, &clip.id, clip.remote_files.values())?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn reconcile_clip_conflict(
        &self,
        scope: &str,
        remote: &ClipItem,
        complete: bool,
    ) -> Result<(), rusqlite::Error> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        if sync_scope_is_active(&tx, scope)? {
            reconcile_remote_clip(&tx, scope, remote, complete)?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn clip_delete_is_explicit(&self, id: &str) -> Result<bool, rusqlite::Error> {
        self.conn.query_row(
            "SELECT explicit_delete = 1 AND undo_until_ms IS NULL FROM clips WHERE id = ?1",
            params![id],
            |row| row.get(0),
        ).optional().map(|explicit| explicit.unwrap_or(false))
    }

    pub fn pending_clip_file_deletions(&self, scope: &str) -> Result<Vec<String>, rusqlite::Error> {
        let mut stmt = self.conn.prepare(
            "SELECT id FROM clip_files_to_delete WHERE account_scope = ?1 AND NOT EXISTS (
                 SELECT 1 FROM clips WHERE clips.id = clip_files_to_delete.clip_id
                     AND undo_until_ms IS NOT NULL
             )",
        )?;
        stmt.query_map(params![scope], |row| row.get(0))?.collect()
    }

    pub fn acknowledge_clip_file_deletion(&self, scope: &str, id: &str) -> Result<(), rusqlite::Error> {
        self.conn.execute(
            "DELETE FROM clip_files_to_delete WHERE account_scope = ?1 AND id = ?2",
            params![scope, id],
        )?;
        Ok(())
    }

    pub fn upsert_snippet(&self, snippet: &SnippetItem) -> Result<(), rusqlite::Error> {
        upsert_snippet_conn(&self.conn, snippet)
    }

    pub fn list_snippets(&self) -> Result<Vec<SnippetItem>, rusqlite::Error> {
        let mut stmt = self.conn.prepare(&format!(
            "SELECT {SNIPPET_COLUMNS}
             FROM snippets
             WHERE deleted = 0
             ORDER BY MAX(created_at_ms, title_changed_at_ms, keyword_changed_at_ms, group_changed_at_ms, content_changed_at_ms) DESC"
        ))?;
        let rows = stmt.query_map([], row_to_snippet)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    pub fn list_dirty_snippets(&self) -> Result<Vec<SnippetItem>, rusqlite::Error> {
        let mut stmt = self.conn.prepare(&format!(
            "SELECT {SNIPPET_COLUMNS}
             FROM snippets
             WHERE needs_sync = 1
             ORDER BY created_at_ms ASC"
        ))?;
        let rows = stmt.query_map([], row_to_snippet)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    pub fn mark_snippet_synced(
        &self,
        id: &str,
        uploaded_newest_ms: i64,
        remote_position: u64,
        account_scope: &str,
    ) -> Result<(), rusqlite::Error> {
        self.conn.execute(
            "UPDATE snippets
             SET remote_position = ?2,
                 account_scope = ?3,
                 needs_sync = CASE
                     WHEN MAX(created_at_ms, title_changed_at_ms, keyword_changed_at_ms, group_changed_at_ms, content_changed_at_ms, deleted_changed_at_ms) = ?4
                     THEN 0
                     ELSE needs_sync
                 END
             WHERE id = ?1",
            params![id, remote_position as i64, account_scope, uploaded_newest_ms],
        )?;
        Ok(())
    }

    pub fn record_use(&self, item_key: &str) -> Result<(), rusqlite::Error> {
        let now = now_millis();
        self.conn.execute(
            "INSERT INTO usage (item_key, use_count, last_used_ms)
             VALUES (?1, 1, ?2)
             ON CONFLICT(item_key) DO UPDATE SET
                use_count = usage.use_count + 1,
                last_used_ms = excluded.last_used_ms",
            params![item_key, now],
        )?;
        Ok(())
    }

    pub fn list_usage(&self) -> Result<Vec<ItemUsage>, rusqlite::Error> {
        let mut stmt = self.conn.prepare(
            "SELECT item_key, use_count, last_used_ms
             FROM usage",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok(ItemUsage {
                item_key: row.get(0)?,
                use_count: row.get::<_, i64>(1)?.max(0) as u64,
                last_used_ms: row.get(2)?,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    pub fn get_sync_bookmark(&self, scope: &str) -> u64 {
        let key = format!("bookmark:{scope}");
        self.conn
            .query_row(
                "SELECT value FROM sync_state WHERE key = ?1",
                params![key],
                |row| row.get::<_, String>(0),
            )
            .ok()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(0)
    }

    /// What the person chose for "Keep clips for" here or on another device, and when. A choice with
    /// time zero was never made, so it is never published.
    pub fn keep_for_state(&self) -> (Option<u32>, i64) {
        let days = self.sync_state_value("keepfor:days").and_then(|v| v.parse::<u32>().ok());
        let chosen_at = self
            .sync_state_value("keepfor:chosen_at")
            .and_then(|v| v.parse::<i64>().ok())
            .unwrap_or(0);
        (days, chosen_at)
    }

    pub fn choose_keep_for(&self, days: u32) -> Result<(), rusqlite::Error> {
        self.set_sync_state("keepfor:days", &days.to_string())?;
        self.set_sync_state("keepfor:chosen_at", &now_millis().to_string())
    }

    /// The settings record last seen on the server for this account, with its position.
    pub fn remote_keep_for(&self, scope: &str) -> Option<(String, u64)> {
        let json = self.sync_state_value(&format!("keepfor:remote:{scope}"))?;
        let position = self
            .sync_state_value(&format!("keepfor:position:{scope}"))
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(0);
        Some((json, position))
    }

    /// Remembers the server's settings record and adopts its choice when it is newer than the local one.
    pub fn store_remote_keep_for(
        &self,
        scope: &str,
        json: &str,
        position: u64,
        adopt: Option<(u32, i64)>,
    ) -> Result<(), rusqlite::Error> {
        self.set_sync_state(&format!("keepfor:remote:{scope}"), json)?;
        self.set_sync_state(&format!("keepfor:position:{scope}"), &position.to_string())?;
        if let Some((days, updated_at)) = adopt
            && updated_at > self.keep_for_state().1
        {
            self.set_sync_state("keepfor:days", &days.to_string())?;
            self.set_sync_state("keepfor:chosen_at", &updated_at.to_string())?;
        }
        self.merge_remote_fields(json)
    }

    fn sync_state_value(&self, key: &str) -> Option<String> {
        self.conn
            .query_row(
                "SELECT value FROM sync_state WHERE key = ?1",
                params![key],
                |row| row.get::<_, String>(0),
            )
            .ok()
    }

    fn set_sync_state(&self, key: &str, value: &str) -> Result<(), rusqlite::Error> {
        self.conn.execute(
            "INSERT INTO sync_state (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![key, value],
        )?;
        Ok(())
    }

    pub fn prepare_account_scope(&self, new_scope: &str) -> Result<bool, rusqlite::Error> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        let previous: Option<String> = tx
            .query_row(
                "SELECT value FROM sync_state WHERE key = 'active_account_scope'",
                [],
                |row| row.get(0),
            )
            .optional()?;
        let switched =
            matches!(previous.as_deref(), Some(old) if !old.is_empty() && old != new_scope);
        if switched {
            if let Some(old_scope) = previous.as_deref() {
                tx.execute("DELETE FROM devices WHERE account_scope = ?1 OR account_scope = ''", params![old_scope])?;
                tx.execute("DELETE FROM sync_retries WHERE account_scope = ?1", params![old_scope])?;
                tx.execute(
                    "DELETE FROM clips WHERE deleted_at_ms IS NULL AND remote_position IS NOT NULL
                       AND COALESCE(NULLIF(account_scope, ''), ?1) = ?1",
                    params![old_scope],
                )?;
                tx.execute(
                    "DELETE FROM snippets WHERE account_scope = ?1 OR (remote_position IS NOT NULL AND (account_scope IS NULL OR account_scope = ''))",
                    params![old_scope],
                )?;
                tx.execute(
                    "DELETE FROM sync_state WHERE key = ?1 OR key = 'bookmark'",
                    params![format!("bookmark:{old_scope}")],
                )?;
            }
            tx.execute(
                "INSERT INTO sync_state (key, value) VALUES (?1, '0')
                 ON CONFLICT(key) DO UPDATE SET value = '0'",
                params![format!("bookmark:{new_scope}")],
            )?;
        }
        tx.execute(
            "DELETE FROM clips WHERE deleted_at_ms IS NOT NULL AND undo_until_ms IS NULL
               AND COALESCE(NULLIF(account_scope, ''), upload_scope, ?2) != ?1",
            params![new_scope, previous],
        )?;
        tx.execute(
            "DELETE FROM clip_files_to_delete WHERE account_scope != ?1",
            params![new_scope],
        )?;
        // Mark any pre-existing unsynced local live clips/snippets for upload to the active account.
        tx.execute(
            "UPDATE clips SET needs_sync = 1, upload_scope = CASE WHEN upload_scope = ?1 THEN upload_scope ELSE NULL END
             WHERE remote_position IS NULL AND (deleted_at_ms IS NULL OR undo_until_ms IS NOT NULL)",
            params![new_scope],
        )?;
        tx.execute(
            "UPDATE clips SET account_scope = ?1 WHERE remote_position IS NOT NULL
               AND (account_scope IS NULL OR account_scope = '')",
            params![new_scope],
        )?;
        tx.execute(
            "UPDATE snippets SET needs_sync = 1, account_scope = ?1
             WHERE deleted = 0 AND remote_position IS NULL AND (account_scope IS NULL OR account_scope = '')",
            params![new_scope],
        )?;
        tx.execute(
            "INSERT INTO sync_state (key, value) VALUES ('active_account_scope', ?1)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![new_scope],
        )?;
        tx.commit()?;
        Ok(switched)
    }

    pub fn list_devices(&self, scope: &str) -> Result<Vec<StoredDevice>, rusqlite::Error> {
        let mut stmt = self.conn.prepare(
            "SELECT name, platform FROM devices WHERE account_scope = ?1 ORDER BY changed_at DESC",
        )?;
        let rows = stmt.query_map(params![scope], |row| {
            Ok(StoredDevice {
                name: row.get(0)?,
                platform: row.get(1)?,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    pub fn list_sync_retries(&self, scope: &str) -> Result<Vec<SyncRetryRecord>, rusqlite::Error> {
        let mut stmt = self.conn.prepare(
            "SELECT collection, id, position, reason
             FROM sync_retries
             WHERE account_scope = ?1 AND NOT (
                 collection = 'clips' AND EXISTS (
                     SELECT 1 FROM clips WHERE clips.id = sync_retries.id AND undo_until_ms IS NOT NULL
                 )
             )
             ORDER BY position ASC",
        )?;
        let rows = stmt.query_map(params![scope], |row| {
            Ok(SyncRetryRecord {
                collection: row.get(0)?,
                id: row.get(1)?,
                position: row.get::<_, i64>(2)?.max(0) as u64,
                reason: row.get(3)?,
            })
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    pub fn get_claimed_pairing_offer(
        &self,
        pairing_id_hex: &str,
        scope: &str,
    ) -> Result<Option<ClaimedPairingOffer>, rusqlite::Error> {
        self.conn
            .query_row(
                "SELECT request_hash_hex, response_b64, expires_at
                 FROM pairing_offers
                 WHERE pairing_id_hex = ?1 AND account_scope = ?2",
                params![pairing_id_hex, scope],
                |row| {
                    Ok(ClaimedPairingOffer {
                        request_hash_hex: row.get(0)?,
                        response_b64: row.get(1)?,
                        expires_at: row.get::<_, i64>(2)?.max(0) as u64,
                    })
                },
            )
            .optional()
    }

    pub fn claim_pairing_offer(
        &self,
        pairing_id_hex: &str,
        scope: &str,
        expires_at: u64,
        request_hash_hex: &str,
        response_b64: &str,
    ) -> Result<(), rusqlite::Error> {
        self.conn.execute(
            "INSERT OR IGNORE INTO pairing_offers (pairing_id_hex, account_scope, expires_at, request_hash_hex, response_b64)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            params![
                pairing_id_hex,
                scope,
                expires_at as i64,
                request_hash_hex,
                response_b64,
            ],
        )?;
        Ok(())
    }

    pub fn prune_expired_pairing_offers(&self, now_secs: u64) -> Result<(), rusqlite::Error> {
        self.conn.execute(
            "DELETE FROM pairing_offers WHERE expires_at <= ?1",
            params![now_secs as i64],
        )?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn apply_pull_batch(
        &mut self,
        scope: &str,
        clips: &[ClipItem],
        snippets: &[SnippetItem],
        devices: &[(String, String, String, u64)],
        notices: &[(NoticeEntry, u64)],
        saved: &[PulledSaved],
        failed_retries: &[SyncRetryRecord],
        resolved_retries: &[(String, String)],
        next_bookmark: Option<u64>,
    ) -> Result<(usize, usize), rusqlite::Error> {
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        if !sync_scope_is_active(&tx, scope)? {
            return Ok((0, 0));
        }
        let mut updated_count = 0usize;
        let mut deleted_count = 0usize;

        for (collection, id) in resolved_retries {
            tx.execute(
                "DELETE FROM sync_retries WHERE account_scope = ?1 AND collection = ?2 AND id = ?3",
                params![scope, collection, id],
            )?;
        }

        for remote in clips {
            match reconcile_remote_clip(&tx, scope, remote, true)? {
                Some(true) => deleted_count += 1,
                Some(false) => updated_count += 1,
                None => {}
            }
        }

        for incoming in snippets {
            let mut remote = incoming.clone();
            remote.account_scope = Some(scope.to_string());
            let merged = if let Some(existing) = get_snippet_tx(&tx, &remote.id)? {
                let mut m = existing.merge_with(&remote);
                m.needs_sync = snippet_differs_from_remote(&m, &remote);
                m
            } else {
                remote.needs_sync = false;
                remote
            };
            upsert_snippet_tx(&tx, &merged)?;
        }

        for (id_hex, name, platform, changed_at) in devices {
            tx.execute(
                "INSERT INTO devices (id_hex, name, platform, changed_at, account_scope)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(id_hex) DO UPDATE SET
                    name = excluded.name,
                    platform = excluded.platform,
                    changed_at = excluded.changed_at,
                    account_scope = excluded.account_scope",
                params![id_hex, name, platform, *changed_at as i64, scope],
            )?;
        }

        notices_store::apply_remote_notices(&tx, scope, notices)?;
        saved_store::apply_remote_saved(&tx, scope, saved)?;

        for retry in failed_retries {
            tx.execute(
                "INSERT INTO sync_retries (account_scope, collection, id, position, reason)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(account_scope, collection, id) DO UPDATE SET
                    position = MAX(sync_retries.position, excluded.position),
                    reason = excluded.reason",
                params![
                    scope,
                    retry.collection,
                    retry.id,
                    retry.position as i64,
                    retry.reason,
                ],
            )?;
        }

        if let Some(bm) = next_bookmark {
            tx.execute(
                "INSERT INTO sync_state (key, value) VALUES (?1, ?2)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![format!("bookmark:{scope}"), bm.to_string()],
            )?;
        }

        migrate_pinned_clips_exec(&tx)?;
        tx.commit()?;
        Ok((updated_count, deleted_count))
    }

    /// Moves pinned and bookmarked text clips into Saved. Returns how many moved.
    pub fn migrate_pinned_clips(&self) -> Result<usize, rusqlite::Error> {
        let tx = Transaction::new_unchecked(&self.conn, TransactionBehavior::Immediate)?;
        let moved = migrate_pinned_clips_exec(&tx)?;
        tx.commit()?;
        Ok(moved)
    }
}

/// The longest text that becomes a Saved item. Longer clips stay protected clips.
const MAX_MIGRATED_BYTES: usize = 64 * 1024;
/// The longest name taken from a clip's first line.
const MAX_MIGRATED_NAME_CHARS: usize = 60;

/// A protected text clip becomes a Saved text item with the clip's own id, so a device that migrates
/// later reaches the same record. Images and long text stay protected.
fn migrate_pinned_clips_exec(conn: &Connection) -> Result<usize, rusqlite::Error> {
    let ids: Vec<String> = {
        let mut stmt = conn.prepare(
            "SELECT id FROM clips WHERE deleted_at_ms IS NULL AND (pinned = 1 OR bookmarked = 1)",
        )?;
        stmt.query_map([], |row| row.get(0))?
            .collect::<Result<Vec<String>, rusqlite::Error>>()?
    };
    let now = now_millis();
    let mut moved = 0usize;
    for id in ids {
        let Some(clip) = get_clip_conn(conn, &id)? else {
            continue;
        };
        let Some(text) = clip
            .text_content
            .as_deref()
            .filter(|t| clip.kind != ClipKind::Image && !t.trim().is_empty() && t.len() <= MAX_MIGRATED_BYTES)
        else {
            continue;
        };
        let stamp = clip
            .pinned_at_ms
            .max(clip.bookmarked_at_ms)
            .max(clip.tags_at_ms);
        let stamp = if stamp > 0 { stamp } else { clip.modified_at_ms };
        let exists = {
            let mut stmt = conn.prepare("SELECT 1 FROM snippets WHERE id = ?1")?;
            stmt.exists(params![clip.id])?
        };
        if !exists {
            let title = clip
                .ai_title
                .as_deref()
                .map(str::trim)
                .filter(|t| !t.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| {
                    text.lines()
                        .map(str::trim)
                        .find(|line| !line.is_empty())
                        .unwrap_or_default()
                        .to_string()
                });
            let title = if title.chars().count() > MAX_MIGRATED_NAME_CHARS {
                let head: String = title.chars().take(MAX_MIGRATED_NAME_CHARS - 1).collect();
                format!("{head}…")
            } else {
                title
            };
            let item = SnippetItem {
                id: clip.id.clone(),
                kind: SavedKind::Text,
                created_at_ms: clip.timestamp_ms,
                title,
                title_changed_at_ms: stamp,
                keyword: None,
                keyword_changed_at_ms: stamp,
                group: clip
                    .tags
                    .first()
                    .map(|tag| tag.trim().to_string())
                    .filter(|tag| !tag.is_empty()),
                group_changed_at_ms: stamp,
                content: text.to_string(),
                content_changed_at_ms: stamp,
                deleted: false,
                deleted_changed_at_ms: stamp,
                remote_position: None,
                needs_sync: true,
                account_scope: None,
                remote_extras: None,
            };
            upsert_snippet_exec(conn, &item)?;
        }
        conn.execute(
            "UPDATE clips
             SET pinned = 0, bookmarked = 0, tags_json = '[]',
                 pinned_at_ms = MAX(?2, pinned_at_ms + 1),
                 bookmarked_at_ms = MAX(?2, bookmarked_at_ms + 1),
                 tags_at_ms = MAX(?2, tags_at_ms + 1),
                 modified_at_ms = MAX(?2, modified_at_ms + 1),
                 needs_sync = 1
             WHERE id = ?1",
            params![clip.id, now],
        )?;
        moved += 1;
    }
    Ok(moved)
}

const CLIP_COLUMNS: &str = "id, kind, text_content, image_bytes, source_app, source_address, \
    source_changed_at_ms, timestamp_ms, modified_at_ms, pinned, pinned_at_ms, bookmarked, \
    bookmarked_at_ms, tags_json, tags_at_ms, ocr_text, search_index, ai_tags_json, ai_title, \
    ai_enriched_at_ms, is_truncated, original_size_bytes, has_rich_content, has_rich_file, \
    device_origin, remote_files_json, remote_extras_json, remote_position, deleted_at_ms, \
    needs_sync, account_scope, source_extras_json, image_thumb";

fn clip_list_columns() -> String {
    CLIP_COLUMNS.replacen("image_bytes", "NULL", 1)
}

const SNIPPET_COLUMNS: &str = "id, created_at_ms, title, title_changed_at_ms, keyword, \
    keyword_changed_at_ms, content, content_changed_at_ms, deleted, deleted_changed_at_ms, \
    remote_position, needs_sync, account_scope, remote_extras_json, \
    group_name, group_changed_at_ms, kind";

fn migrate_schema(conn: &Connection) -> Result<(), rusqlite::Error> {
    let clip_cols = table_columns(conn, "clips")?;
    let clip_migrations = [
        ("source_changed_at_ms", "ALTER TABLE clips ADD COLUMN source_changed_at_ms INTEGER"),
        ("pinned_at_ms", "ALTER TABLE clips ADD COLUMN pinned_at_ms INTEGER NOT NULL DEFAULT 0"),
        ("bookmarked_at_ms", "ALTER TABLE clips ADD COLUMN bookmarked_at_ms INTEGER NOT NULL DEFAULT 0"),
        ("tags_at_ms", "ALTER TABLE clips ADD COLUMN tags_at_ms INTEGER NOT NULL DEFAULT 0"),
        ("ocr_text", "ALTER TABLE clips ADD COLUMN ocr_text TEXT"),
        ("search_index", "ALTER TABLE clips ADD COLUMN search_index TEXT"),
        ("ai_tags_json", "ALTER TABLE clips ADD COLUMN ai_tags_json TEXT NOT NULL DEFAULT '[]'"),
        ("ai_title", "ALTER TABLE clips ADD COLUMN ai_title TEXT"),
        ("ai_enriched_at_ms", "ALTER TABLE clips ADD COLUMN ai_enriched_at_ms INTEGER"),
        ("is_truncated", "ALTER TABLE clips ADD COLUMN is_truncated INTEGER NOT NULL DEFAULT 0"),
        ("original_size_bytes", "ALTER TABLE clips ADD COLUMN original_size_bytes INTEGER"),
        ("has_rich_content", "ALTER TABLE clips ADD COLUMN has_rich_content INTEGER NOT NULL DEFAULT 0"),
        ("has_rich_file", "ALTER TABLE clips ADD COLUMN has_rich_file INTEGER NOT NULL DEFAULT 0"),
        ("device_origin", "ALTER TABLE clips ADD COLUMN device_origin TEXT NOT NULL DEFAULT ''"),
        ("remote_files_json", "ALTER TABLE clips ADD COLUMN remote_files_json TEXT"),
        ("remote_extras_json", "ALTER TABLE clips ADD COLUMN remote_extras_json TEXT"),
        ("needs_sync", "ALTER TABLE clips ADD COLUMN needs_sync INTEGER NOT NULL DEFAULT 0"),
        ("account_scope", "ALTER TABLE clips ADD COLUMN account_scope TEXT"),
        ("source_extras_json", "ALTER TABLE clips ADD COLUMN source_extras_json TEXT"),
        ("image_thumb", "ALTER TABLE clips ADD COLUMN image_thumb BLOB"),
        ("undo_until_ms", "ALTER TABLE clips ADD COLUMN undo_until_ms INTEGER"),
    ];
    let mut added_clocks = false;
    for (col, sql) in clip_migrations {
        if !clip_cols.contains(col) {
            conn.execute(sql, [])?;
            if col == "pinned_at_ms" {
                added_clocks = true;
            }
        }
    }
    if added_clocks {
        conn.execute(
            "UPDATE clips SET pinned_at_ms = modified_at_ms, bookmarked_at_ms = modified_at_ms, tags_at_ms = modified_at_ms WHERE pinned_at_ms = 0",
            [],
        )?;
    }

    if !clip_cols.contains("upload_scope") {
        let tx = Transaction::new_unchecked(conn, TransactionBehavior::Immediate)?;
        tx.execute_batch(
            "ALTER TABLE clips ADD COLUMN upload_scope TEXT;
             ALTER TABLE clips ADD COLUMN explicit_delete INTEGER NOT NULL DEFAULT 0;
             UPDATE clips SET upload_scope = NULLIF(account_scope, ''), account_scope = NULL
             WHERE remote_position IS NULL;"
        )?;
        tx.execute(
            "UPDATE clips SET explicit_delete = 1
             WHERE deleted_at_ms IS NOT NULL AND (undo_until_ms IS NOT NULL OR deleted_at_ms > timestamp_ms)",
            [],
        )?;
        tx.execute(
            "DELETE FROM clips WHERE deleted_at_ms IS NOT NULL AND undo_until_ms IS NULL
               AND (needs_sync = 0 OR (remote_position IS NULL AND upload_scope IS NULL))",
            [],
        )?;
        tx.execute(
            &format!("UPDATE clips SET {SCRUB_CLIP} WHERE deleted_at_ms IS NOT NULL AND undo_until_ms IS NULL"),
            [],
        )?;
        tx.commit()?;
    }

    let snippet_cols = table_columns(conn, "snippets")?;
    let snippet_migrations = [
        ("created_at_ms", "ALTER TABLE snippets ADD COLUMN created_at_ms INTEGER NOT NULL DEFAULT 0"),
        ("title_changed_at_ms", "ALTER TABLE snippets ADD COLUMN title_changed_at_ms INTEGER NOT NULL DEFAULT 0"),
        ("keyword_changed_at_ms", "ALTER TABLE snippets ADD COLUMN keyword_changed_at_ms INTEGER NOT NULL DEFAULT 0"),
        ("content_changed_at_ms", "ALTER TABLE snippets ADD COLUMN content_changed_at_ms INTEGER NOT NULL DEFAULT 0"),
        ("deleted", "ALTER TABLE snippets ADD COLUMN deleted INTEGER NOT NULL DEFAULT 0"),
        ("deleted_changed_at_ms", "ALTER TABLE snippets ADD COLUMN deleted_changed_at_ms INTEGER NOT NULL DEFAULT 0"),
        ("remote_position", "ALTER TABLE snippets ADD COLUMN remote_position INTEGER"),
        ("needs_sync", "ALTER TABLE snippets ADD COLUMN needs_sync INTEGER NOT NULL DEFAULT 0"),
        ("account_scope", "ALTER TABLE snippets ADD COLUMN account_scope TEXT"),
        ("remote_extras_json", "ALTER TABLE snippets ADD COLUMN remote_extras_json TEXT"),
        ("group_name", "ALTER TABLE snippets ADD COLUMN group_name TEXT"),
        ("group_changed_at_ms", "ALTER TABLE snippets ADD COLUMN group_changed_at_ms INTEGER NOT NULL DEFAULT 0"),
        ("kind", "ALTER TABLE snippets ADD COLUMN kind INTEGER NOT NULL DEFAULT 0"),
    ];
    let mut added_snippet_clocks = false;
    for (col, sql) in snippet_migrations {
        if !snippet_cols.contains(col) {
            conn.execute(sql, [])?;
            if col == "created_at_ms" {
                added_snippet_clocks = true;
            }
        }
    }
    if added_snippet_clocks {
        conn.execute(
            "UPDATE snippets SET created_at_ms = updated_at_ms, title_changed_at_ms = updated_at_ms, keyword_changed_at_ms = updated_at_ms, content_changed_at_ms = updated_at_ms, deleted_changed_at_ms = updated_at_ms WHERE created_at_ms = 0",
            [],
        )?;
    }

    let device_cols = table_columns(conn, "devices")?;
    if !device_cols.contains("account_scope") {
        conn.execute(
            "ALTER TABLE devices ADD COLUMN account_scope TEXT NOT NULL DEFAULT ''",
            [],
        )?;
    }

    Ok(())
}

fn table_columns(conn: &Connection, table: &str) -> Result<HashSet<String>, rusqlite::Error> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let rows = stmt.query_map([], |row| row.get::<_, String>(1))?;
    let mut cols = HashSet::new();
    for row in rows {
        cols.insert(row?);
    }
    Ok(cols)
}

fn restrict_sqlite_sidecar_files(db_path: &Path) {
    let _ = set_private_file_permissions(db_path);
    let wal = PathBuf::from(format!("{}-wal", db_path.display()));
    let shm = PathBuf::from(format!("{}-shm", db_path.display()));
    let _ = set_private_file_permissions(&wal);
    let _ = set_private_file_permissions(&shm);
}

fn get_clip_conn(conn: &Connection, id: &str) -> Result<Option<ClipItem>, rusqlite::Error> {
    let mut stmt = conn.prepare(&format!("SELECT {CLIP_COLUMNS} FROM clips WHERE id = ?1"))?;
    stmt.query_row(params![id], row_to_clip).optional()
}

fn sqlite_position(position: u64) -> Result<i64, rusqlite::Error> {
    i64::try_from(position).map_err(|err| rusqlite::Error::ToSqlConversionFailure(Box::new(err)))
}

fn sync_scope_is_active(conn: &Connection, scope: &str) -> Result<bool, rusqlite::Error> {
    conn.query_row(
        &format!("SELECT {ACTIVE_SYNC_SCOPE} IS ?1"),
        params![scope],
        |row| row.get(0),
    )
}

fn queue_clip_file_deletions<'a>(
    tx: &Transaction<'_>,
    scope: &str,
    clip_id: &str,
    files: impl Iterator<Item = &'a FileDescriptor>,
) -> Result<(), rusqlite::Error> {
    for file in files {
        tx.execute(
            "INSERT OR IGNORE INTO clip_files_to_delete (account_scope, id, clip_id) VALUES (?1, ?2, ?3)",
            params![scope, file.id, clip_id],
        )?;
    }
    Ok(())
}

fn reconcile_remote_clip(
    tx: &Transaction<'_>,
    scope: &str,
    incoming: &ClipItem,
    complete: bool,
) -> Result<Option<bool>, rusqlite::Error> {
    let mut remote = incoming.clone();
    remote.account_scope = Some(scope.to_string());
    let Some(local) = get_clip_conn(tx, &remote.id)? else {
        if remote.is_deleted() || !complete {
            return Ok(None);
        }
        upsert_clip_exec(tx, &remote)?;
        return Ok(Some(false));
    };
    let (undo_until, explicit_delete, upload_scope): (Option<i64>, bool, Option<String>) = tx.query_row(
        "SELECT undo_until_ms, explicit_delete, upload_scope FROM clips WHERE id = ?1",
        params![remote.id],
        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    )?;
    let owner = local.account_scope.as_deref().or(upload_scope.as_deref());
    if owner.is_some_and(|owner| owner != scope) || local.remote_position >= remote.remote_position {
        return Ok(None);
    }

    if undo_until.is_some() {
        tx.execute(
            "INSERT INTO sync_retries (account_scope, collection, id, position, reason)
             VALUES (?1, 'clips', ?2, ?3, 'Waiting for clip undo')
             ON CONFLICT(account_scope, collection, id) DO UPDATE SET position = MAX(position, excluded.position)",
            params![scope, remote.id, remote.remote_position.map(sqlite_position).transpose()?],
        )?;
        return Ok(None);
    }

    let mut merged = if explicit_delete && !remote.is_deleted() {
        let mut deleted = local.clone();
        let remote_clock = remote.modified_at_ms
            .max(remote.timestamp_ms)
            .max(remote.protection_clock_ms());
        let stamp = deleted.modified_at_ms.max(remote_clock.saturating_add(1));
        deleted.deleted_at_ms = Some(stamp);
        deleted.modified_at_ms = stamp;
        deleted.remote_position = remote.remote_position;
        deleted.account_scope = remote.account_scope.clone();
        queue_clip_file_deletions(
            tx, scope, &deleted.id,
            deleted.remote_files.values().filter(|previous| {
                !remote.remote_files.values().any(|current| current.id == previous.id)
            }),
        )?;
        deleted.remote_files = remote.remote_files.clone();
        deleted
    } else {
        local.merge_with(&remote)
    };
    merged.needs_sync = clip_differs_from_remote(&merged, &remote);
    if merged.is_deleted() && !merged.needs_sync {
        queue_clip_file_deletions(tx, scope, &merged.id, merged.remote_files.values())?;
        tx.execute("DELETE FROM clips WHERE id = ?1", params![merged.id])?;
    } else {
        upsert_clip_exec(tx, &merged)?;
    }
    Ok(Some(merged.is_deleted()))
}

fn get_snippet_tx(tx: &Transaction<'_>, id: &str) -> Result<Option<SnippetItem>, rusqlite::Error> {
    let mut stmt = tx.prepare(&format!("SELECT {SNIPPET_COLUMNS} FROM snippets WHERE id = ?1"))?;
    stmt.query_row(params![id], row_to_snippet).optional()
}

fn upsert_clip_conn(conn: &Connection, clip: &ClipItem) -> Result<(), rusqlite::Error> {
    upsert_clip_exec(conn, clip)
}

fn thumbnail_for_clip(clip: &ClipItem) -> Option<Vec<u8>> {
    let bytes = clip.image_bytes.as_deref()?;
    if let Some(thumb) = clip.image_thumb.as_ref().filter(|thumb| !thumb.is_empty()) {
        return Some(thumb.clone());
    }
    thumbnail_png(bytes)
}

fn thumbnail_png(bytes: &[u8]) -> Option<Vec<u8>> {
    let img = match image::load_from_memory(bytes) {
        Ok(img) => img,
        Err(err) => {
            eprintln!("yank: could not decode a clipboard image for its thumbnail: {err}");
            return None;
        }
    };
    let thumb = img.thumbnail(THUMB_MAX_EDGE_PX, THUMB_MAX_EDGE_PX);
    let mut out = Cursor::new(Vec::new());
    if let Err(err) = thumb.write_to(&mut out, image::ImageFormat::Png) {
        eprintln!("yank: could not encode a clipboard thumbnail: {err}");
        return None;
    }
    Some(out.into_inner())
}

fn upsert_clip_exec(conn: &Connection, clip: &ClipItem) -> Result<(), rusqlite::Error> {
    let tags_json = serde_json::to_string(&clip.tags).unwrap_or_else(|_| "[]".to_string());
    let ai_tags_json = serde_json::to_string(&clip.ai_tags).unwrap_or_else(|_| "[]".to_string());
    let remote_files_json = if clip.remote_files.is_empty() {
        None
    } else {
        serde_json::to_string(&clip.remote_files).ok()
    };
    let remote_extras_json = clip
        .remote_extras
        .as_ref()
        .filter(|m| !m.is_empty())
        .and_then(|m| serde_json::to_string(m).ok());
    let source_extras_json = clip
        .source_extras
        .as_ref()
        .filter(|m| !m.is_empty())
        .and_then(|m| serde_json::to_string(m).ok());
    let image_thumb = thumbnail_for_clip(clip);

    conn.execute(
        "INSERT INTO clips (
            id, kind, text_content, image_bytes, source_app, source_address, source_changed_at_ms,
            timestamp_ms, modified_at_ms, pinned, pinned_at_ms, bookmarked, bookmarked_at_ms,
            tags_json, tags_at_ms, ocr_text, search_index, ai_tags_json, ai_title,
            ai_enriched_at_ms, is_truncated, original_size_bytes, has_rich_content, has_rich_file,
            device_origin, remote_files_json, remote_extras_json, remote_position, deleted_at_ms,
            needs_sync, account_scope, source_extras_json, image_thumb
         ) VALUES (
            ?1, ?2, ?3, ?4, ?5, ?6, ?7,
            ?8, ?9, ?10, ?11, ?12, ?13,
            ?14, ?15, ?16, ?17, ?18, ?19,
            ?20, ?21, ?22, ?23, ?24,
            ?25, ?26, ?27, ?28, ?29,
            ?30, ?31, ?32, ?33
         )
         ON CONFLICT(id) DO UPDATE SET
            kind = excluded.kind,
            text_content = excluded.text_content,
            image_bytes = excluded.image_bytes,
            image_thumb = excluded.image_thumb,
            source_app = excluded.source_app,
            source_address = excluded.source_address,
            source_changed_at_ms = excluded.source_changed_at_ms,
            timestamp_ms = excluded.timestamp_ms,
            modified_at_ms = excluded.modified_at_ms,
            pinned = excluded.pinned,
            pinned_at_ms = excluded.pinned_at_ms,
            bookmarked = excluded.bookmarked,
            bookmarked_at_ms = excluded.bookmarked_at_ms,
            tags_json = excluded.tags_json,
            tags_at_ms = excluded.tags_at_ms,
            ocr_text = excluded.ocr_text,
            search_index = excluded.search_index,
            ai_tags_json = excluded.ai_tags_json,
            ai_title = excluded.ai_title,
            ai_enriched_at_ms = excluded.ai_enriched_at_ms,
            is_truncated = excluded.is_truncated,
            original_size_bytes = excluded.original_size_bytes,
            has_rich_content = excluded.has_rich_content,
            has_rich_file = excluded.has_rich_file,
            device_origin = excluded.device_origin,
            remote_files_json = excluded.remote_files_json,
            remote_extras_json = excluded.remote_extras_json,
            source_extras_json = excluded.source_extras_json,
            remote_position = COALESCE(excluded.remote_position, clips.remote_position),
            deleted_at_ms = excluded.deleted_at_ms,
            needs_sync = excluded.needs_sync,
            account_scope = COALESCE(excluded.account_scope, clips.account_scope),
            upload_scope = CASE WHEN excluded.remote_position IS NOT NULL THEN NULL ELSE clips.upload_scope END",
        params![
            clip.id,
            clip.kind.as_str(),
            clip.text_content,
            clip.image_bytes,
            clip.source_app,
            clip.source_address,
            clip.source_changed_at_ms,
            clip.timestamp_ms,
            clip.modified_at_ms,
            i32::from(clip.pinned),
            clip.pinned_at_ms,
            i32::from(clip.bookmarked),
            clip.bookmarked_at_ms,
            tags_json,
            clip.tags_at_ms,
            clip.ocr_text,
            clip.search_index,
            ai_tags_json,
            clip.ai_title,
            clip.ai_enriched_at_ms,
            i32::from(clip.is_truncated),
            clip.original_size_bytes,
            i32::from(clip.has_rich_content),
            i32::from(clip.has_rich_file),
            clip.device_origin,
            remote_files_json,
            remote_extras_json,
            clip.remote_position.map(sqlite_position).transpose()?,
            clip.deleted_at_ms,
            i32::from(clip.needs_sync),
            clip.account_scope,
            source_extras_json,
            image_thumb,
        ],
    )?;
    Ok(())
}

fn upsert_snippet_conn(conn: &Connection, snippet: &SnippetItem) -> Result<(), rusqlite::Error> {
    upsert_snippet_exec(conn, snippet)
}

fn upsert_snippet_tx(tx: &Transaction<'_>, snippet: &SnippetItem) -> Result<(), rusqlite::Error> {
    upsert_snippet_exec(tx, snippet)
}

fn upsert_snippet_exec(conn: &Connection, snippet: &SnippetItem) -> Result<(), rusqlite::Error> {
    let extras_json = snippet
        .remote_extras
        .as_ref()
        .filter(|m| !m.is_empty())
        .and_then(|m| serde_json::to_string(m).ok());
    conn.execute(
        "INSERT INTO snippets (
            id, created_at_ms, title, title_changed_at_ms, keyword, keyword_changed_at_ms,
            content, content_changed_at_ms, updated_at_ms, deleted, deleted_changed_at_ms,
            remote_position, needs_sync, account_scope, remote_extras_json,
            group_name, group_changed_at_ms, kind
         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18)
         ON CONFLICT(id) DO UPDATE SET
            created_at_ms = excluded.created_at_ms,
            title = excluded.title,
            title_changed_at_ms = excluded.title_changed_at_ms,
            keyword = excluded.keyword,
            keyword_changed_at_ms = excluded.keyword_changed_at_ms,
            content = excluded.content,
            content_changed_at_ms = excluded.content_changed_at_ms,
            updated_at_ms = excluded.updated_at_ms,
            deleted = excluded.deleted,
            deleted_changed_at_ms = excluded.deleted_changed_at_ms,
            remote_position = COALESCE(excluded.remote_position, snippets.remote_position),
            needs_sync = excluded.needs_sync,
            account_scope = COALESCE(excluded.account_scope, snippets.account_scope),
            remote_extras_json = excluded.remote_extras_json,
            group_name = excluded.group_name,
            group_changed_at_ms = excluded.group_changed_at_ms,
            kind = excluded.kind",
        params![
            snippet.id,
            snippet.created_at_ms,
            snippet.title,
            snippet.title_changed_at_ms,
            snippet.keyword,
            snippet.keyword_changed_at_ms,
            snippet.content,
            snippet.content_changed_at_ms,
            snippet.newest_change_ms(),
            i32::from(snippet.deleted),
            snippet.deleted_changed_at_ms,
            snippet.remote_position.map(|p| p as i64),
            i32::from(snippet.needs_sync),
            snippet.account_scope,
            extras_json,
            snippet.group,
            snippet.group_changed_at_ms,
            snippet.kind.to_db(),
        ],
    )?;
    Ok(())
}

fn row_to_clip(row: &rusqlite::Row<'_>) -> Result<ClipItem, rusqlite::Error> {
    let kind_str: String = row.get(1)?;
    let modified_at_ms: i64 = row.get(8)?;
    let pinned_at_raw: i64 = row.get(10)?;
    let bookmarked_at_raw: i64 = row.get(12)?;
    let tags_json: String = row.get(13)?;
    let tags_at_raw: i64 = row.get(14)?;
    let ai_tags_json: String = row.get(17)?;
    let remote_files_json: Option<String> = row.get(25)?;
    let remote_extras_json: Option<String> = row.get(26)?;
    let remote_pos: Option<i64> = row.get(27)?;

    let tags: Vec<String> = serde_json::from_str(&tags_json).unwrap_or_default();
    let ai_tags: Vec<String> = serde_json::from_str(&ai_tags_json).unwrap_or_default();
    let remote_files: BTreeMap<String, FileDescriptor> = remote_files_json
        .as_deref()
        .and_then(|s| serde_json::from_str(s).ok())
        .unwrap_or_default();
    let remote_extras: Option<serde_json::Map<String, serde_json::Value>> = remote_extras_json
        .as_deref()
        .and_then(|s| serde_json::from_str(s).ok());
    let source_extras_json: Option<String> = row.get(31)?;
    let source_extras: Option<serde_json::Map<String, serde_json::Value>> =
        match source_extras_json.as_deref() {
            Some(raw) => match serde_json::from_str(raw) {
                Ok(map) => Some(map),
                Err(err) => {
                    eprintln!("yank: could not read clip source extras: {err}");
                    None
                }
            },
            None => None,
        };

    Ok(ClipItem {
        id: row.get(0)?,
        kind: ClipKind::from_db(&kind_str),
        text_content: row.get(2)?,
        image_bytes: row.get(3)?,
        image_thumb: row.get(32)?,
        source_app: row.get(4)?,
        source_address: row.get(5)?,
        source_changed_at_ms: row.get(6)?,
        source_extras,
        timestamp_ms: row.get(7)?,
        modified_at_ms,
        pinned: row.get::<_, i32>(9)? != 0,
        pinned_at_ms: if pinned_at_raw == 0 {
            modified_at_ms
        } else {
            pinned_at_raw
        },
        bookmarked: row.get::<_, i32>(11)? != 0,
        bookmarked_at_ms: if bookmarked_at_raw == 0 {
            modified_at_ms
        } else {
            bookmarked_at_raw
        },
        tags,
        tags_at_ms: if tags_at_raw == 0 {
            modified_at_ms
        } else {
            tags_at_raw
        },
        ocr_text: row.get(15)?,
        search_index: row.get(16)?,
        ai_tags,
        ai_title: row.get(18)?,
        ai_enriched_at_ms: row.get(19)?,
        is_truncated: row.get::<_, i32>(20)? != 0,
        original_size_bytes: row.get(21)?,
        has_rich_content: row.get::<_, i32>(22)? != 0,
        has_rich_file: row.get::<_, i32>(23)? != 0,
        device_origin: row.get(24)?,
        remote_files,
        remote_extras,
        remote_position: remote_pos.map(|p| p.max(0) as u64),
        deleted_at_ms: row.get(28)?,
        needs_sync: row.get::<_, i32>(29)? != 0,
        account_scope: row.get(30)?,
    })
}

fn row_to_snippet(row: &rusqlite::Row<'_>) -> Result<SnippetItem, rusqlite::Error> {
    let keyword_raw: Option<String> = row.get(4)?;
    let keyword = keyword_raw.filter(|k| !k.is_empty());
    let remote_pos: Option<i64> = row.get(10)?;
    let extras_json: Option<String> = row.get(13)?;
    let remote_extras = extras_json
        .as_deref()
        .and_then(|s| serde_json::from_str(s).ok());
    let group_raw: Option<String> = row.get(14)?;
    Ok(SnippetItem {
        id: row.get(0)?,
        kind: SavedKind::from_db(row.get(16)?),
        created_at_ms: row.get(1)?,
        title: row.get(2)?,
        title_changed_at_ms: row.get(3)?,
        keyword,
        keyword_changed_at_ms: row.get(5)?,
        group: group_raw.filter(|g| !g.is_empty()),
        group_changed_at_ms: row.get(15)?,
        content: row.get(6)?,
        content_changed_at_ms: row.get(7)?,
        deleted: row.get::<_, i32>(8)? != 0,
        deleted_changed_at_ms: row.get(9)?,
        remote_position: remote_pos.map(|p| p.max(0) as u64),
        needs_sync: row.get::<_, i32>(11)? != 0,
        account_scope: row.get(12)?,
        remote_extras,
    })
}

fn clip_differs_from_remote(merged: &ClipItem, remote: &ClipItem) -> bool {
    if merged.deleted_at_ms != remote.deleted_at_ms {
        return true;
    }
    if merged.is_deleted() {
        return false;
    }
    merged.pinned != remote.pinned
        || merged.pinned_at_ms != remote.pinned_at_ms
        || merged.bookmarked != remote.bookmarked
        || merged.bookmarked_at_ms != remote.bookmarked_at_ms
        || merged.tags != remote.tags
        || merged.tags_at_ms != remote.tags_at_ms
        || merged.timestamp_ms != remote.timestamp_ms
        || merged.modified_at_ms != remote.modified_at_ms
}

pub fn snippet_differs_from_remote(merged: &SnippetItem, remote: &SnippetItem) -> bool {
    merged.deleted != remote.deleted
        || merged.deleted_changed_at_ms != remote.deleted_changed_at_ms
        || merged.created_at_ms != remote.created_at_ms
        || merged.title != remote.title
        || merged.title_changed_at_ms != remote.title_changed_at_ms
        || merged.keyword != remote.keyword
        || merged.keyword_changed_at_ms != remote.keyword_changed_at_ms
        || merged.group != remote.group
        || merged.group_changed_at_ms != remote.group_changed_at_ms
        || merged.content != remote.content
        || merged.content_changed_at_ms != remote.content_changed_at_ms
}

fn max_option_u64(a: Option<u64>, b: Option<u64>) -> Option<u64> {
    match (a, b) {
        (Some(x), Some(y)) => Some(x.max(y)),
        (Some(x), None) | (None, Some(x)) => Some(x),
        (None, None) => None,
    }
}

fn like_contains(needle: &str) -> String {
    let mut escaped = String::with_capacity(needle.len() + 2);
    escaped.push('%');
    for ch in needle.chars() {
        if matches!(ch, '%' | '_' | '\\') {
            escaped.push('\\');
        }
        escaped.push(ch);
    }
    escaped.push('%');
    escaped
}

pub fn now_millis() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn format_compact_age(timestamp_ms: i64) -> String {
    let elapsed_sec = ((now_millis() - timestamp_ms) / 1000).max(0);
    if elapsed_sec < 60 {
        "now".to_string()
    } else if elapsed_sec < 3600 {
        format!("{}m", elapsed_sec / 60)
    } else if elapsed_sec < 86_400 {
        format!("{}h", elapsed_sec / 3600)
    } else if elapsed_sec < 604_800 {
        format!("{}d", elapsed_sec / 86_400)
    } else {
        format!("{}w", elapsed_sec / 604_800)
    }
}

fn format_bytes(len: usize) -> String {
    if len < 1024 {
        format!("{len} B")
    } else if len < 1024 * 1024 {
        format!("{} KB", len / 1024)
    } else {
        format!("{:.1} MB", len as f64 / (1024.0 * 1024.0))
    }
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    let mut chars = text.chars();
    let prefix: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{prefix}…")
    } else {
        prefix
    }
}

pub fn detect_css_color(text: &str) -> Option<String> {
    if text.is_empty() || text.len() > 48 || text.contains('\n') {
        return None;
    }
    if let Some(hex) = text.strip_prefix('#')
        && matches!(hex.len(), 3 | 6 | 8)
        && hex.chars().all(|c| c.is_ascii_hexdigit())
    {
        return Some(text.to_string());
    }
    let lower = text.to_ascii_lowercase();
    if (lower.starts_with("rgb(") || lower.starts_with("rgba(")) && lower.ends_with(')') {
        return Some(text.to_string());
    }
    if (lower.starts_with("hsl(") || lower.starts_with("hsla(")) && lower.ends_with(')') {
        return Some(text.to_string());
    }
    None
}

fn is_link_text(text: &str) -> bool {
    if text.is_empty() || text.chars().any(char::is_whitespace) {
        return false;
    }
    url::Url::parse(text)
        .map(|u| (u.scheme() == "http" || u.scheme() == "https") && u.host_str().is_some())
        .unwrap_or(false)
}

fn looks_like_code(text: &str) -> bool {
    if text.contains('{') && text.contains('}') {
        return true;
    }
    const SIGNALS: [&str; 14] = [
        "fn ",
        "func ",
        "function ",
        "const ",
        "let ",
        "def ",
        "class ",
        "import ",
        "#include",
        "=>",
        "</",
        "git ",
        "curl ",
        "sudo ",
    ];
    if SIGNALS.iter().any(|sig| text.contains(sig)) {
        return true;
    }
    let lines: Vec<&str> = text.lines().collect();
    let indented = lines
        .iter()
        .filter(|l| l.starts_with("  ") || l.starts_with('\t'))
        .count();
    lines.len() >= 3 && indented >= 2
}

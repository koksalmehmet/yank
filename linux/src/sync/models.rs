// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::sync::crypto::FileDescriptor;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShareExpiryChoice {
    OneView,
    OneDay,
    SevenDays,
}

impl ShareExpiryChoice {
    pub fn label(self) -> &'static str {
        match self {
            Self::OneView => "Opens once · expires in 7 days",
            Self::OneDay => "Expires in 1 day",
            Self::SevenDays => "Expires in 7 days",
        }
    }

    pub fn is_one_view(self) -> bool {
        matches!(self, Self::OneView)
    }

    pub fn ttl_seconds(self) -> i64 {
        const DAY: i64 = 24 * 60 * 60;
        match self {
            Self::OneView | Self::SevenDays => 7 * DAY,
            Self::OneDay => DAY,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerInfo {
    pub versions: Vec<u8>,
    pub max_record_bytes: u64,
    pub max_file_bytes: u64,
    pub max_wait_seconds: u64,
}

impl Default for ServerInfo {
    fn default() -> Self {
        Self {
            versions: vec![1],
            max_record_bytes: 1_048_576,
            max_file_bytes: 268_435_456,
            max_wait_seconds: 30,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteRecord {
    pub collection: String,
    pub id: String,
    pub position: u64,
    pub salt: String,
    pub ciphertext: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChangePage {
    pub records: Vec<RemoteRecord>,
    pub next: u64,
    pub more: bool,
    pub inbox: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecordIndexEntry {
    pub collection: String,
    pub id: String,
    pub position: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecordIndexPage {
    pub records: Vec<RecordIndexEntry>,
    pub next: String,
    pub more: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RemoteInboxItem {
    pub id: String,
    pub enc: String,
    pub ciphertext: String,
    #[serde(default)]
    pub source: String,
    #[serde(default)]
    pub kind: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct InboxPage {
    pub items: Vec<RemoteInboxItem>,
    pub next: String,
    pub more: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AccountMarker {
    pub v: u8,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RecordEnvelope {
    pub v: u8,
    #[serde(default)]
    pub files: BTreeMap<String, FileDescriptor>,
    pub item: serde_json::Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipAnnotationClocks {
    pub pinned_at: i64,
    pub bookmarked_at: i64,
    pub tags_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipSourceWire {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub address: Option<String>,
    pub changed_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LiveClipWire {
    #[serde(rename = "type")]
    pub clip_type: String,
    pub timestamp: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_app: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text_content: Option<String>,
    #[serde(default)]
    pub has_text_file: bool,
    #[serde(default)]
    pub has_image_file: bool,
    #[serde(default)]
    pub has_rich_file: bool,
    #[serde(default)]
    pub has_rich_content: bool,
    #[serde(default)]
    pub is_pinned: bool,
    #[serde(default)]
    pub is_bookmarked: bool,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ocr_text: Option<String>,
    #[serde(default)]
    pub is_truncated: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub original_size_bytes: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub search_index: Option<String>,
    #[serde(default)]
    pub ai_tags: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ai_title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ai_enriched_at: Option<i64>,
    pub modified_at: i64,
    #[serde(default)]
    pub device_origin: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub annotation_clocks: Option<ClipAnnotationClocks>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<ClipSourceWire>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipWire {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub deleted_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clip: Option<LiveClipWire>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SnippetFieldWire<T> {
    pub value: T,
    pub changed_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SnippetWire {
    pub created_at: i64,
    pub name: SnippetFieldWire<String>,
    pub keyword: SnippetFieldWire<Option<String>>,
    pub text: SnippetFieldWire<String>,
    pub deleted: SnippetFieldWire<bool>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceField<T> {
    pub value: T,
    pub changed_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceRecordWire {
    pub v: u8,
    pub id: String,
    pub name: DeviceField<String>,
    pub platform: DeviceField<String>,
    pub push_handle: DeviceField<Option<String>>,
    pub request_hash: DeviceField<Option<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receives_clips: Option<DeviceField<bool>>,
}

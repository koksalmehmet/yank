// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

use crate::sync::crypto::FileDescriptor;
use serde::{Deserialize, Deserializer, Serialize};
use std::collections::BTreeMap;

/// A date below this is in seconds, not milliseconds (docs/SYNC-ITEMS.md).
const SECONDS_BELOW: i64 = 100_000_000_000;
const MILLISECONDS_PER_SECOND: i64 = 1000;

/// A date from a record, in milliseconds. A writer that stored seconds is read correctly.
pub fn to_millis(time: i64) -> i64 {
    if time < SECONDS_BELOW {
        time.saturating_mul(MILLISECONDS_PER_SECOND)
    } else {
        time
    }
}

/// For `deserialize_with` on a date field.
fn millis<'de, D: Deserializer<'de>>(deserializer: D) -> Result<i64, D::Error> {
    i64::deserialize(deserializer).map(to_millis)
}

/// For `deserialize_with` on an optional date field. Add `default` beside it.
fn millis_option<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<i64>, D::Error> {
    Option::<i64>::deserialize(deserializer).map(|time| time.map(to_millis))
}

/// For `deserialize_with` on a device record's change time.
fn millis_unsigned<'de, D: Deserializer<'de>>(deserializer: D) -> Result<u64, D::Error> {
    let time = i64::deserialize(deserializer)?;
    Ok(u64::try_from(to_millis(time)).unwrap_or(0))
}

/// A shared link opens once and expires after this many days.
pub const SHARE_LINK_DAYS: i64 = 7;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerInfo {
    pub versions: Vec<u8>,
    pub max_record_bytes: u64,
    pub max_file_bytes: u64,
    pub max_wait_seconds: u64,
    #[serde(default)]
    pub features: Vec<String>,
    #[serde(default)]
    pub resumable_upload: bool,
}

impl ServerInfo {
    /// A server without this feature never rotates the account key, so devices cannot be removed one by one.
    pub fn rotates_keys(&self) -> bool {
        self.has_feature("key-rotation")
    }

    /// A server without this feature cannot carry pairing 2, so a new device is added with the typed code.
    pub fn supports_pairing_2(&self) -> bool {
        self.has_feature("pairing-2")
    }

    fn has_feature(&self, name: &str) -> bool {
        self.features.iter().any(|feature| feature == name)
    }
}

pub const EMAIL_TOKEN_KIND: &str = "email";
pub const EMAIL_TOKEN_NAME: &str = "Email";
pub const WEBHOOK_TOKEN_KIND: &str = "webhook";
pub const WEBHOOK_TOKEN_NAME: &str = "Send to Yank by email";
pub const BROWSER_SAVE_TOKEN_NAME: &str = "Save from the browser";

/// One named token that lets something send into this account's inbox.
#[derive(Debug, Clone, Deserialize)]
pub struct InboxToken {
    pub id: String,
    pub name: String,
    pub kind: String,
}

impl InboxToken {
    /// The "Send to Yank by email" and "Save from the browser" switches make and remove their own tokens. Every other
    /// token is the person's.
    pub fn is_other(&self) -> bool {
        !self.is_email_switch_token() && !self.is_browser_save_token()
    }

    /// The "Save from the browser" switch owns the one webhook token with its name.
    pub fn is_browser_save_token(&self) -> bool {
        self.kind == WEBHOOK_TOKEN_KIND && self.name == BROWSER_SAVE_TOKEN_NAME
    }

    pub fn is_email_switch_token(&self) -> bool {
        self.kind == EMAIL_TOKEN_KIND || (self.kind == WEBHOOK_TOKEN_KIND && self.name == WEBHOOK_TOKEN_NAME)
    }
}

/// A token as the server shows it once, right after it is made.
#[derive(Debug, Deserialize)]
pub struct IssuedInboxToken {
    pub id: String,
    pub token: String,
}

#[derive(Debug, Default, Deserialize)]
pub struct InboxTokenList {
    #[serde(default)]
    pub tokens: Vec<InboxToken>,
}

/// A device signed in to the account on the server. The wrap key and its mac let a later key change reach the device.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerDevice {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub current: bool,
    pub request_hash: Option<String>,
    pub thumbprint: Option<String>,
    pub wrap_key: Option<String>,
    pub mac: Option<String>,
    #[serde(default)]
    pub wrap_pending: bool,
    #[serde(default)]
    pub last_seen_at: i64,
    #[serde(default)]
    pub last_used_at: i64,
    #[serde(default)]
    pub created_at: i64,
}

impl ServerDevice {
    /// The server's own sighting; the older field is for a server that has none, and a device never seen falls
    /// back to the day it was added.
    pub fn seen_at(&self) -> i64 {
        [self.last_seen_at, self.last_used_at, self.created_at]
            .into_iter()
            .find(|at| *at > 0)
            .unwrap_or(0)
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerDeviceList {
    #[serde(default)]
    pub gated: bool,
    #[serde(default)]
    pub epoch: u32,
    #[serde(default)]
    pub recovery: bool,
    /// When the recovery data was last set, in seconds, if the server says.
    #[serde(default)]
    pub recovery_set_at: Option<i64>,
    /// The public recovery data of the account, when it has a recovery key of its own.
    #[serde(default)]
    pub recovery_data: Option<ServerRecoveryData>,
    #[serde(default)]
    pub devices: Vec<ServerDevice>,
}

/// The public part of the recovery key's data, as the server keeps it. All fields are unpadded base64url.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerRecoveryData {
    pub handle: String,
    pub key: String,
    pub seal_key: String,
    pub mac: String,
}

/// The recovery data a device uploads, alone or inside a rotation: the data above and the key chain sealed to the
/// recovery seal key. A replacement also names the epoch of the chain the blob seals.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecoveryBody {
    pub handle: String,
    pub key: String,
    pub seal_key: String,
    pub mac: String,
    pub blob: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub epoch: Option<u32>,
}

#[derive(Debug, Serialize)]
pub struct RecoveryFetchBody {
    pub handle: String,
}

/// What the server holds for a recovery handle: the sealed key chain.
#[derive(Debug, Deserialize)]
pub struct ServerRecoveryBlob {
    pub blob: String,
}

/// The rotating device's own entry, with its device mac under the data key of every key but the newest.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RotateSender {
    pub thumbprint: String,
    pub wrap_key: String,
    pub macs: Vec<String>,
    pub name: String,
    pub kind: String,
}

/// A device that stays: its new mac and the chain sealed to it. The rotating device's own `wrapped` is empty.
#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RotateWrap {
    pub id: String,
    pub wrap_key: String,
    pub mac: String,
    pub wrapped: String,
}

/// `POST /v1/account/rotate`: the account switches to the next epoch in one step.
#[derive(Debug, Serialize)]
pub struct RotateBody {
    pub from: u32,
    pub to: u32,
    pub remove: String,
    pub authority: String,
    pub recovery: RecoveryBody,
    pub sender: RotateSender,
    pub wraps: Vec<RotateWrap>,
    pub drop: Vec<String>,
}

/// The device that rotated the key, as the server hands it to a device that has a wrap waiting. `macs` holds its
/// device mac under the data key of each key of the new chain except the newest, in the order of the chain.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerWrapSender {
    pub thumbprint: String,
    pub wrap_key: String,
    pub macs: Vec<String>,
    pub name: String,
    pub kind: String,
}

/// The new key chain that a rotation sealed for this device.
#[derive(Debug, Clone, Deserialize)]
pub struct ServerSelfWrap {
    pub epoch: u32,
    pub sender: ServerWrapSender,
    pub wrapped: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WrapKeyBody {
    pub wrap_key: String,
    pub mac: String,
    pub r#ref: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ApproveDeviceBody {
    pub thumbprint: String,
    pub name: String,
    pub kind: String,
    pub request_hash: String,
    pub wrap_key: String,
    pub mac: String,
}

impl Default for ServerInfo {
    fn default() -> Self {
        Self {
            versions: vec![1],
            max_record_bytes: 1_048_576,
            max_file_bytes: 268_435_456,
            max_wait_seconds: 30,
            features: Vec::new(),
            resumable_upload: false,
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
    #[serde(deserialize_with = "millis")]
    pub pinned_at: i64,
    #[serde(deserialize_with = "millis")]
    pub bookmarked_at: i64,
    #[serde(deserialize_with = "millis")]
    pub tags_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipSourceWire {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub address: Option<String>,
    #[serde(deserialize_with = "millis")]
    pub changed_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LiveClipWire {
    #[serde(rename = "type")]
    pub clip_type: String,
    #[serde(deserialize_with = "millis")]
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
    #[serde(default, skip_serializing_if = "Option::is_none", deserialize_with = "millis_option")]
    pub ai_enriched_at: Option<i64>,
    #[serde(deserialize_with = "millis")]
    pub modified_at: i64,
    #[serde(default)]
    pub device_origin: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub annotation_clocks: Option<ClipAnnotationClocks>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<ClipSourceWire>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipWire {
    #[serde(default, skip_serializing_if = "Option::is_none", deserialize_with = "millis_option")]
    pub deleted_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clip: Option<LiveClipWire>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SnippetFieldWire<T> {
    pub value: T,
    #[serde(deserialize_with = "millis")]
    pub changed_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SnippetWire {
    #[serde(deserialize_with = "millis")]
    pub created_at: i64,
    pub name: SnippetFieldWire<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keyword: Option<SnippetFieldWire<Option<String>>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<SnippetFieldWire<Option<String>>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<SnippetFieldWire<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub address: Option<SnippetFieldWire<String>>,
    pub deleted: SnippetFieldWire<bool>,
}

/// The settings record: one flat object with the "Keep clips for" choice and the time it was chosen.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SettingsWire {
    pub history_limit: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retention_minutes: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retention_days: Option<i64>,
    #[serde(deserialize_with = "millis")]
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceField<T> {
    pub value: T,
    #[serde(deserialize_with = "millis_unsigned")]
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

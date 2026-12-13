// SPDX-FileCopyrightText: 2026 koksalmehmet
// SPDX-License-Identifier: AGPL-3.0-only

//! The links Yank opens: `<server>/pair#<code>` from a device that offers a place in its account, and
//! `<server>/invite#<payload>`, a single-use link that sets up the first device of a server.

use crate::sync::crypto::{normalize_server_address, pairing_code_capability};
use crate::sync::private::SyncProvider;
use crate::sync::secret_store::{CustomHeader, validate_custom_headers};
use crate::sync::strip_default_port;
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::Deserialize;
use std::collections::BTreeMap;

const PAIR_PATH: &str = "/pair";
const INVITE_PATH: &str = "/invite";
const LEGACY_PAIRING_PREFIX: &str = "yank-pair:";
const RECOVERY_NOTE_PREFIX: &str = "Yank recovery key for ";
const INVITE_VERSION: u8 = 1;
const PRINTABLE_ASCII: std::ops::RangeInclusive<u8> = b'!'..=b'~';

/// A pairing code and the server that holds its mailbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairingLink {
    pub server_address: String,
    pub code: String,
}

/// The server a person was invited to, with the one-time token, the web client address and the headers it needs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InviteLink {
    pub server_address: String,
    pub token: String,
    pub provider: Option<SyncProvider>,
    pub web_client_address: Option<String>,
    pub headers: Vec<CustomHeader>,
}

/// The note a saved recovery key leaves on the clipboard: the server it belongs to, then the key.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecoveryNote {
    pub server_address: String,
    pub key: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SyncLink {
    Pairing(PairingLink),
    Invite(InviteLink),
}

impl SyncLink {
    pub fn preferred_provider(&self) -> Option<SyncProvider> {
        match self {
            Self::Pairing(link) => SyncProvider::infer(&link.server_address),
            Self::Invite(link) => link
                .provider
                .or_else(|| SyncProvider::infer(&link.server_address)),
        }
    }
}

#[derive(Deserialize)]
struct InvitePayload {
    v: u8,
    t: String,
    #[serde(default)]
    w: Option<String>,
    #[serde(default)]
    h: Option<BTreeMap<String, String>>,
    #[serde(default)]
    n: Option<SyncProvider>,
}

/// The text the QR code and the copied link carry. The code stays after the `#`, so no server sees it.
pub fn pairing_link(server_address: &str, compact_code: &str) -> String {
    format!("{}{PAIR_PATH}#{compact_code}", strip_default_port(server_address))
}

/// The text a copied recovery key carries, so pasting it later needs no server address typed.
pub fn recovery_note(server_address: &str, key: &str) -> String {
    format!("{RECOVERY_NOTE_PREFIX}{}\n{key}", strip_default_port(server_address))
}

/// Reads a pasted recovery note, or None when the text is not one.
pub fn parse_recovery_note(raw: &str) -> Option<RecoveryNote> {
    let mut lines = raw.lines().map(str::trim).filter(|line| !line.is_empty());
    let address = lines.next()?.strip_prefix(RECOVERY_NOTE_PREFIX)?;
    let key = lines.collect::<Vec<_>>().join(" ");
    if key.is_empty() {
        return None;
    }
    Some(RecoveryNote {
        server_address: normalize_server_address(address.trim()).ok()?,
        key,
    })
}

/// Reads a pairing or invite link, or None when the text is neither.
pub fn parse_link(raw: &str) -> Option<SyncLink> {
    let text = raw.trim();
    if let Some(rest) = text.strip_prefix(LEGACY_PAIRING_PREFIX) {
        let (address, code) = rest.split_once('#')?;
        return parse_pairing(address, code).map(SyncLink::Pairing);
    }
    let (head, fragment) = text.split_once('#')?;
    if let Some(address) = head.strip_suffix(PAIR_PATH) {
        parse_pairing(address, fragment).map(SyncLink::Pairing)
    } else if let Some(address) = head.strip_suffix(INVITE_PATH) {
        parse_invite(address, fragment).map(SyncLink::Invite)
    } else {
        None
    }
}

fn parse_pairing(raw_address: &str, code: &str) -> Option<PairingLink> {
    if code.is_empty() || code.chars().any(|c| c.is_whitespace() || c == '-') {
        return None;
    }
    let server_address = normalize_server_address(raw_address).ok()?;
    pairing_code_capability(code).ok()?;
    Some(PairingLink {
        server_address,
        code: code.to_string(),
    })
}

fn parse_invite(raw_address: &str, fragment: &str) -> Option<InviteLink> {
    let server_address = normalize_server_address(raw_address).ok()?;
    let decoded = URL_SAFE_NO_PAD.decode(fragment).ok()?;
    let payload: InvitePayload = serde_json::from_slice(&decoded).ok()?;
    if payload.v != INVITE_VERSION
        || payload.n == Some(SyncProvider::Direct)
        || payload.t.is_empty()
        || !payload.t.bytes().all(|byte| PRINTABLE_ASCII.contains(&byte))
    {
        return None;
    }
    let headers: Vec<CustomHeader> = payload
        .h
        .unwrap_or_default()
        .into_iter()
        .map(|(name, value)| CustomHeader { name, value })
        .collect();
    validate_custom_headers(&headers).ok()?;
    Some(InviteLink {
        server_address,
        token: payload.t,
        provider: payload.n,
        web_client_address: payload.w.filter(|address| !address.is_empty()),
        headers,
    })
}
